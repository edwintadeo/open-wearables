"""Tests for the daily run that replaces an always-on worker and beat."""

from datetime import datetime, timedelta, timezone
from unittest.mock import MagicMock

import pytest
from pytest_mock import MockerFixture

from app.constants.celery_tasks import CeleryTask
from app.main import celery_app
from scripts import run_queued_work
from scripts.run_queued_work import is_idle, upkeep, wait_until

IDLE: dict[str, list] = {"daily@host": []}


@pytest.fixture
def inspect(mocker: MockerFixture) -> MagicMock:
    mocker.patch.object(run_queued_work, "get_redis_client").return_value.llen.return_value = 0
    inspect = mocker.patch.object(celery_app.control, "inspect").return_value
    inspect.active.return_value = inspect.reserved.return_value = inspect.scheduled.return_value = IDLE
    return inspect


def owed(day: int) -> set[str]:
    return {name for name, _ in upkeep(celery_app, datetime(2026, 12, day, tzinfo=timezone.utc))}


def test_upkeep_never_reads_providers() -> None:
    assert CeleryTask.SYNC_ALL_USERS in {e["task"] for e in celery_app.conf.beat_schedule.values()}
    assert CeleryTask.SYNC_ALL_USERS not in owed(15)
    assert {CeleryTask.ROLL_UP_QUEUED_DAYS, CeleryTask.FINALIZE_STALE_SLEEPS} <= owed(15)


def test_monthly_work_waits_for_its_day() -> None:
    assert CeleryTask.RENEW_OURA_WEBHOOKS not in owed(15)
    assert CeleryTask.RENEW_OURA_WEBHOOKS in owed(1)


def test_idle_needs_an_answer_from_the_worker(inspect: MagicMock) -> None:
    assert is_idle(celery_app, ["default"])
    inspect.active.return_value = None
    assert not is_idle(celery_app, ["default"])


def test_waiting_and_running_tasks_are_pending(mocker: MockerFixture, inspect: MagicMock) -> None:
    inspect.active.return_value = {"daily@host": [{"id": "1"}]}
    assert not is_idle(celery_app, ["default"])
    inspect.active.return_value = IDLE
    mocker.patch.object(run_queued_work, "get_redis_client").return_value.llen.side_effect = [0, 1]
    assert not is_idle(celery_app, ["default", "sdk_sync"])


@pytest.mark.parametrize(("delay", "idle"), [(timedelta(seconds=5), False), (timedelta(hours=6), True)])
def test_only_retries_due_in_this_run_hold_it_open(inspect: MagicMock, delay: timedelta, idle: bool) -> None:
    eta = (datetime.now(timezone.utc) + delay).isoformat()
    inspect.scheduled.return_value = {"daily@host": [{"eta": eta, "request": {}}]}
    assert is_idle(celery_app, ["default"]) is idle


def test_a_single_quiet_poll_is_not_enough(mocker: MockerFixture) -> None:
    mocker.patch.object(run_queued_work.time, "sleep")
    polls = iter([True, False, True, True, True])
    assert wait_until(lambda: next(polls), seconds=60, times=3)
    assert next(polls, None) is None


def test_nothing_is_queued_without_a_worker(mocker: MockerFixture) -> None:
    mocker.patch.object(run_queued_work, "wait_until", return_value=False)
    send = mocker.patch.object(celery_app, "send_task")
    assert run_queued_work.main(["default"]) == 1
    send.assert_not_called()


@pytest.mark.parametrize(("failed", "code"), [(False, 0), (True, 1)])
def test_failed_upkeep_fails_the_run(mocker: MockerFixture, failed: bool, code: int) -> None:
    mocker.patch.object(run_queued_work, "wait_until", return_value=True)
    mocker.patch.object(celery_app, "send_task").return_value.failed.return_value = failed
    assert run_queued_work.main(["default"]) == code
