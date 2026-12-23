from datetime import datetime, timedelta, timezone
from typing import Any, cast
from unittest.mock import create_autospec

import pytest
from pytest_mock import MockerFixture
from sqlalchemy.orm import Session

from app.integrations.celery.tasks.sync_vendor_data_task import sync_vendor_data
from app.models import ActivitySyncState, SeriesAggregate, UserConnection
from app.repositories import activity_sync_repository as repo
from app.schemas.sync_status import SyncRunContext, SyncScope, SyncSource, SyncStatus
from app.services.providers.sync_247_result import Sync247Result
from app.services.providers.withings import activity_sync
from app.services.providers.withings.data_247 import Withings247Data
from app.services.providers.withings.handlers.rpc_client import WithingsPaginationError
from app.services.providers.withings.oauth import WithingsOAuth
from app.services.providers.withings.strategy import WithingsStrategy
from app.utils.context import sync_run_context
from app.utils.exceptions import ConflictError, ProviderError
from tests.factories import UserConnectionFactory

NOW = datetime(2026, 10, 26, 13, tzinfo=timezone.utc)
STAMP = int(NOW.timestamp()) - 60
RPC = "app.services.providers.withings.handlers.rpc_client.withings_request"


def connected() -> UserConnection:
    return cast(UserConnection, UserConnectionFactory(provider="withings"))


def row(day: str = "2026-10-25", steps: int = 1200, modified: int = STAMP) -> dict[str, Any]:
    return dict(
        date=day, timezone="Europe/Madrid", steps=steps, distance=567.21, calories=23.4, modified=modified, brand=1
    )


@pytest.fixture
def handler() -> Withings247Data:
    return Withings247Data("withings", "https://wbsapi.withings.net", create_autospec(WithingsOAuth, instance=True))


def test_calendar_pulls_and_replay(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    conn = connected()
    original, corrected = row(), row(steps=950, modified=STAMP + 4)
    rpc = mocker.patch(
        RPC,
        side_effect=[
            {"activities": [original]},
            {"activities": [original]},
            {"activities": [corrected]},
            {"activities": []},
            {"activities": [corrected]},
            {"activities": []},
            {"activities": [corrected]},
        ],
    )
    for offset in (0, 1, 24, 168):
        now = NOW + timedelta(hours=offset)
        count = handler._live_activity(db, conn.user_id, now)
        assert count == 3
        assert db.query(SeriesAggregate).count() == 3
    requests = [c.kwargs["params"] for c in rpc.call_args_list]
    assert all(("lastupdate" in p) != ("startdateymd" in p) for p in requests)
    assert requests[1]["startdateymd"] == "2026-09-26"
    assert requests[1]["enddateymd"] == "2026-10-25"
    assert requests[2]["lastupdate"] == STAMP - 1
    assert requests[3]["lastupdate"] == STAMP + 3
    assert requests[4]["startdateymd"] == "2026-10-20"
    assert requests[6]["startdateymd"] == "2026-10-03"
    totals = repo.stored_days(db, conn.user_id, "withings", {"steps"}, {NOW.date() - timedelta(days=1)})
    assert len(totals) == 1
    assert totals[0].total == 950
    assert totals[0].start == datetime(2026, 10, 24, 22, tzinfo=timezone.utc)


def test_late_update_and_two_accounts(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    first, second = connected(), connected()
    late = row("2026-01-03", steps=0)
    rpc = mocker.patch(
        RPC,
        side_effect=[
            {"activities": [late], "more": 1, "offset": 1},
            {"activities": [row()]},
            {"activities": [row()]},
            {"activities": []},
            {"activities": []},
        ],
    )
    count = handler._live_activity(db, first.user_id, NOW)
    assert count == 6
    assert rpc.call_args_list[1].kwargs["params"]["offset"] == 1
    assert handler._live_activity(db, second.user_id, NOW) == 0
    assert repo.checkpoint(db, first.user_id, "withings").modified == STAMP
    assert repo.checkpoint(db, second.user_id, "withings").modified is None
    assert repo.stored_days(db, second.user_id, "withings", {"steps"}, {NOW.date()}) == []


@pytest.mark.parametrize("bad", [{"more": 1, "offset": 0, "activities": [row()]}, {}, {"activities": None}])
def test_bad_page_no_checkpoint(db: Session, mocker: MockerFixture, handler: Withings247Data, bad: dict) -> None:
    conn = connected()
    mocker.patch(RPC, return_value=bad)
    with pytest.raises(WithingsPaginationError):
        handler._live_activity(db, conn.user_id, NOW)
    assert db.query(ActivitySyncState).count() == db.query(SeriesAggregate).count() == 0


def test_alerts_and_tie_breaks(mocker: MockerFixture) -> None:
    alarm = mocker.patch.object(activity_sync, "alert")
    assert activity_sync.merge_days([[row(), row()], [row(), row() | {"brand": 18}]], NOW) == [row()]
    alarm.assert_called_once_with("duplicate_snapshot", 1)
    with pytest.raises(ProviderError):
        activity_sync.merge_days([[row()], [row(steps=0)]], NOW)
    alarm.assert_called_with("conflicting_snapshots", 1)
    for invalid in [{"modified": None}, {"distance": None}, {"timezone": "Bad/Zone"}, {"modified": STAMP + 5000}]:
        with pytest.raises(ProviderError):
            activity_sync.merge_days([[row() | invalid]], NOW)
    assert activity_sync.merge_days([[row()], [row(steps=3, modified=STAMP - 1)]], NOW) == [row()]


def test_stale_worker_and_missing_source_never_overwrite(
    db: Session, mocker: MockerFixture, handler: Withings247Data
) -> None:
    user = connected().user_id
    stale = repo.checkpoint(db, user, "withings")
    mocker.patch(
        RPC, side_effect=[{"activities": [row()]}, {"activities": [row()]}, {"activities": []}, {"activities": []}]
    )
    handler._live_activity(db, user, NOW)
    with pytest.raises(ConflictError):
        activity_sync.persist(db, user, stale, NOW + timedelta(minutes=1), 0, STAMP + 1, [])
    db.rollback()
    alarm = mocker.patch.object(activity_sync, "alert")
    handler._live_activity(db, user, NOW + timedelta(days=1))
    alarm.assert_called_once_with("absent_at_provider", 1)
    assert repo.checkpoint(db, user, "withings").succeeded == NOW + timedelta(days=1)
    assert db.query(SeriesAggregate).filter_by(sum=1200).count() == 1
    assert db.query(SeriesAggregate).count() == 3


def test_reconnection_resets_cursor_but_refresh_does_not(
    db: Session, mocker: MockerFixture, handler: Withings247Data
) -> None:
    conn = connected()
    mocker.patch(RPC, return_value={"activities": [row()]})
    handler._live_activity(db, conn.user_id, NOW)
    handler.connection_repo.update_tokens(db, conn, "test", "test", 3600)
    assert repo.checkpoint(db, conn.user_id, "withings").modified == STAMP
    handler.connection_repo.update_connection_info(db, conn, "test", "test", 3600)
    assert repo.checkpoint(db, conn.user_id, "withings").modified is None
    assert db.query(SeriesAggregate).count() == 3


def test_audit_cannot_skip_a_concurrent_delta(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    user = connected().user_id
    later = row(steps=1400, modified=STAMP + 20)
    mocker.patch(RPC, side_effect=[{"activities": [row()]}, {"activities": [later]}])
    handler._live_activity(db, user, NOW)
    assert repo.checkpoint(db, user, "withings").modified == STAMP
    assert db.query(SeriesAggregate).filter_by(sum=1400).count() == 1


def test_incomplete_persistence_blocks_progress(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    conn = connected()
    db.commit()
    mocker.patch(RPC, return_value={"activities": [row()]})
    mocker.patch.object(activity_sync.timeseries_service, "bulk_create_samples", return_value=0)
    alarm = mocker.patch.object(activity_sync, "alert")
    with pytest.raises(ConflictError):
        handler._live_activity(db, conn.user_id, NOW)
    db.rollback()
    alarm.assert_called_with("write_mismatch")
    assert repo.checkpoint(db, conn.user_id, "withings").modified is None


def test_commit_failure_rolls_back_samples_and_checkpoint(
    db: Session, mocker: MockerFixture, handler: Withings247Data
) -> None:
    user = connected().user_id
    db.commit()
    mocker.patch(RPC, return_value={"activities": [row()]})
    mocker.patch.object(handler, "save_measures", return_value=0)
    mocker.patch.object(handler, "save_sleep", return_value=0)
    intraday = mocker.patch.object(handler, "save_intraday_activity", return_value=0)
    mocker.patch.object(db, "commit", side_effect=RuntimeError("simulated failure"))
    with sync_run_context(
        SyncRunContext(run_id="test", source=SyncSource.PULL, scope=SyncScope.LIVE, unbounded_live_pull=True)
    ):
        result = handler.load_and_save_all(db, user, NOW - timedelta(hours=1), NOW)
    assert result.outcomes["activity"].status == SyncStatus.FAILED
    intraday.assert_not_called()
    assert db.query(ActivitySyncState).count() == db.query(SeriesAggregate).count() == 0


@pytest.mark.parametrize("outcome", ["failure", "truncated", "missing", "ok"])
def test_worker_marker(db: Session, mocker: MockerFixture, outcome: str) -> None:
    conn = connected()
    task = "app.integrations.celery.tasks.sync_vendor_data_task"
    mocker.patch(task + ".SessionLocal").return_value.__enter__.return_value = db
    strategy = WithingsStrategy()
    mocker.patch(task + ".ProviderFactory.get_provider", return_value=strategy)
    mocker.patch.object(strategy.workouts, "load_data", return_value=True)
    result = Sync247Result("withings")
    if outcome == "failure":
        result.fail("activity", RuntimeError("test"))
    elif outcome != "missing":
        result.record("activity", 3, truncated=outcome == "truncated")
    result.record("sleep", 1)
    mocker.patch.object(strategy.data_247, "load_and_save_all", return_value=result)
    reply = sync_vendor_data(str(conn.user_id))
    db.refresh(conn)
    assert (conn.last_synced_at is not None) == (outcome == "ok")
    assert reply["providers_synced"]["withings"]["success"] == (outcome == "ok")


def test_silence_not_inactivity(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    user = connected().user_id
    mocker.patch(RPC, return_value={"activities": []})
    alarm = mocker.patch.object(activity_sync, "alert")
    handler._live_activity(db, user, NOW)
    activity_sync.check_silence(db, NOW + timedelta(minutes=30))
    alarm.assert_not_called()
    activity_sync.check_silence(db, NOW + timedelta(days=1))
    alarm.assert_called_once_with("pull_overdue", 1)


def test_late_correction_fixed_and_reported(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    user = connected().user_id
    late = row("2026-03-29")
    correction = row("2026-03-29", steps=2500, modified=STAMP + 20)
    alarm = mocker.patch.object(activity_sync, "alert")
    mocker.patch(RPC, side_effect=[{"activities": [late]}, {"activities": []}, {"activities": [correction]}])
    handler._live_activity(db, user, NOW)
    handler._live_activity(db, user, NOW + timedelta(hours=1))
    assert db.query(SeriesAggregate).count() == 3
    alarm.assert_called_with("revised_totals", 1)
    assert repo.checkpoint(db, user, "withings").modified == STAMP + 20


def test_live_poll_routes_through_real_writer(db: Session, mocker: MockerFixture) -> None:
    conn = connected()
    task = "app.integrations.celery.tasks.sync_vendor_data_task"
    mocker.patch(task + ".SessionLocal").return_value.__enter__.return_value = db
    strategy = WithingsStrategy()
    mocker.patch(task + ".ProviderFactory.get_provider", return_value=strategy)
    mocker.patch.object(strategy.workouts, "load_data", return_value=0)
    mocker.patch.object(strategy.data_247, "save_measures", return_value=0)
    mocker.patch.object(strategy.data_247, "save_sleep", return_value=0)
    minutes = mocker.patch.object(strategy.data_247, "save_intraday_activity", return_value=0)
    stamp = int(datetime.now(timezone.utc).timestamp()) - 60
    rpc = mocker.patch(RPC, side_effect=[{"activities": [row(modified=stamp)]}, {"activities": []}, {"activities": []}])
    answer = sync_vendor_data(str(conn.user_id))
    activity = answer["providers_synced"]["withings"]["params"]["data_247"]["tasks"]["activity"]
    assert activity["status"] == "success"
    assert activity["items_reported"] == 3
    assert "lastupdate" in rpc.call_args_list[0].kwargs["params"]
    assert minutes.call_args.args[-1] == []
    assert repo.checkpoint(db, conn.user_id, "withings").modified == stamp
    assert db.query(SeriesAggregate).count() == 3


def test_duplicate_storage_and_midnight_are_not_summed(
    db: Session, mocker: MockerFixture, handler: Withings247Data
) -> None:
    user = connected().user_id
    moved = row(steps=1500, modified=STAMP + 60) | {"timezone": "America/New_York"}
    mocker.patch(
        RPC,
        side_effect=[
            {"activities": [row()]},
            {"activities": []},
            {"activities": [moved]},
            {"activities": [row(steps=1700, modified=STAMP + 120)]},
        ],
    )
    alarm = mocker.patch.object(activity_sync, "alert")
    handler._live_activity(db, user, NOW)
    handler._live_activity(db, user, NOW + timedelta(hours=1))
    alarm.assert_called_once_with("local_midnight_changed", 1)
    stored = db.query(SeriesAggregate).filter_by(sum=1200).one()
    assert db.query(SeriesAggregate).count() == 3
    stored.count = 2
    db.commit()
    alarm.reset_mock()
    handler._live_activity(db, user, NOW + timedelta(hours=2))
    alarm.assert_called_once_with("duplicate_stored_day", 1)
    assert db.query(SeriesAggregate).filter_by(sum=1700).count() == 0
    assert db.query(SeriesAggregate).count() == 3


def test_unusable_row_is_not_acknowledged(db: Session, mocker: MockerFixture, handler: Withings247Data) -> None:
    user = connected().user_id
    future = row("2026-10-24", modified=STAMP + 90_000)
    mocker.patch(RPC, side_effect=[{"activities": [future, row()]}, {"activities": []}])
    alarm = mocker.patch.object(activity_sync, "alert")
    handler._live_activity(db, user, NOW)
    alarm.assert_called_once_with("invalid_activity", 1)
    assert repo.checkpoint(db, user, "withings").modified == STAMP
    assert db.query(SeriesAggregate).count() == 3


def test_later_snapshot_settles_a_conflict(mocker: MockerFixture) -> None:
    alarm = mocker.patch.object(activity_sync, "alert")
    other, newer = row("2026-10-24"), row(steps=1300, modified=STAMP + 5)
    assert activity_sync.merge_days([[row(), other], [row(steps=0)]], NOW) == [other]
    alarm.assert_called_once_with("conflicting_snapshots", 1)
    alarm.reset_mock()
    assert activity_sync.merge_days([[row()], [row(steps=0), newer]], NOW) == [newer]
    alarm.assert_called_once_with("duplicate_snapshot", 1)


@pytest.mark.parametrize("problem", ["timezone", "omitted", "incomplete"])
def test_one_bad_day_does_not_stop_the_following_days(
    db: Session, mocker: MockerFixture, handler: Withings247Data, problem: str
) -> None:
    """Replays 40 daily pulls against a provider that honours both filters."""
    user = connected().user_id
    remote: dict[str, dict[str, Any]] = {}

    def report(at: datetime, steps: int = 1000) -> dict[str, Any]:
        entry = row(at.date().isoformat(), steps=steps, modified=int(at.timestamp()) - 60)
        remote[entry["date"]] = entry
        return entry

    def reply(*_: Any, params: dict[str, Any], **__: Any) -> dict[str, Any]:
        if "lastupdate" in params:
            found = [r for r in remote.values() if r["modified"] >= params["lastupdate"]]
        else:
            found = [r for day, r in remote.items() if params["startdateymd"] <= day <= params["enddateymd"]]
        return {"activities": [dict(r) for r in found]}

    mocker.patch(RPC, side_effect=reply)
    bad = report(NOW)
    handler._live_activity(db, user, NOW)
    if problem == "omitted":
        del remote[bad["date"]]
    else:
        bad |= {"steps": 1500, "modified": bad["modified"] + 3600}
        bad |= {"timezone": "America/New_York"} if problem == "timezone" else {"calories": None}
    for offset in range(1, 41):
        now = NOW + timedelta(days=offset)
        report(now)
        handler._live_activity(db, user, now)
    days = {NOW.date() + timedelta(days=offset) for offset in range(41)}
    totals = {t.day: t.total for t in repo.stored_days(db, user, "withings", {"steps"}, days)}
    assert totals == dict.fromkeys(days, 1000)
