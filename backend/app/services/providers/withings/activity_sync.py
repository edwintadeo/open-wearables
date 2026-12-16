"""Daily Withings totals: a live modification cursor plus bounded calendar audits."""

from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from math import isfinite
from typing import Any
from uuid import UUID
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from pydantic import ValidationError

from app.config import settings
from app.database import DbSession
from app.mappings import SERIES_VALUE_SCALE
from app.repositories import activity_sync_repository as repo
from app.schemas.enums import SeriesType
from app.schemas.model_crud.activities import TimeSeriesSampleCreate
from app.schemas.providers.withings import WithingsActivity
from app.services.timeseries_service import timeseries_service
from app.utils.exceptions import ConflictError, ProviderError
from app.utils.structured_logging import get_logger

logger = get_logger(__name__)

CORE = {SeriesType.steps.value, SeriesType.distance_walking_running.value, SeriesType.active_energy.value}
PROVIDER = "withings"


def alert(reason: str, count: int = 1) -> None:
    logger.warning(
        "Withings daily activity integrity",
        provider=PROVIDER,
        action="activity_integrity",
        reason=reason,
        count=count,
        alert=True,
    )


def check_silence(db: DbSession, now: datetime) -> None:
    # Count successful empty responses as heartbeats, not the age of the last measurement.
    overdue = repo.overdue_count(db, PROVIDER, now - timedelta(seconds=3 * settings.sync_interval_seconds))
    if overdue:
        alert("pull_overdue", overdue)


def audit_window(state: repo.ActivityCheckpoint, today: date) -> int:
    if state.weekly is None or today - state.weekly >= timedelta(days=7):
        return 30
    if state.daily is None or state.daily < today:
        return 7
    return 0


def merge_days(batches: list[list[dict[str, Any]]], now: datetime) -> list[dict[str, Any]]:
    """One snapshot per local date. A later modification can legitimately reduce a total."""
    chosen: dict[date, tuple[int, WithingsActivity, dict[str, Any]]] = {}
    duplicates = 0
    for batch in batches:
        seen: set[date] = set()
        for row in batch:
            try:
                entry = WithingsActivity.model_validate(row)
                if entry.brand == 18:  # an external tracker echoed through Withings
                    continue
                modified = row.get("modified")
                if type(modified) is not int or modified <= 0 or modified > int(now.timestamp()) + 300:
                    raise ValueError
                if not entry.timezone or row.get("date") != entry.date.isoformat():
                    raise ValueError
                if any(v is None or not isfinite(v) for v in (entry.steps, entry.distance, entry.calories)):
                    raise ValueError
                ZoneInfo(entry.timezone)
            except (ValidationError, ValueError, ZoneInfoNotFoundError, TypeError):
                alert("invalid_activity")
                raise ProviderError(PROVIDER, "Invalid daily activity or modification time") from None
            if entry.date in seen:
                duplicates += 1
            seen.add(entry.date)
            prior = chosen.get(entry.date)
            if prior and modified == prior[0] and entry != prior[1]:
                alert("conflicting_snapshots")
                raise ProviderError(PROVIDER, "Ambiguous daily activity snapshots")
            if not prior or modified > prior[0]:
                chosen[entry.date] = (modified, entry, row)
    if duplicates:
        alert("duplicate_snapshot", duplicates)
    return [chosen[key][2] for key in sorted(chosen)]


def _stored(db: DbSession, user_id: UUID, days: set[date]) -> dict[tuple[date, str], repo.StoredDay]:
    totals = repo.stored_days(db, user_id, PROVIDER, CORE, days)
    indexed = {(row.day, row.code): row for row in totals}
    if len(indexed) != len(totals) or any(row.count != 1 for row in totals):
        alert("duplicate_stored_day")
        raise ConflictError("More than one provider total for a local day")
    return indexed


def persist(
    db: DbSession,
    user_id: UUID,
    state: repo.ActivityCheckpoint,
    now: datetime,
    window: int,
    modified: int | None,
    samples: list[TimeSeriesSampleCreate],
) -> int:
    """Compare, write and verify under the connection lock. No network calls in this transaction."""
    if repo.checkpoint(db, user_id, PROVIDER, lock=True) != state or (state.succeeded and state.succeeded >= now):
        raise ConflictError("Withings activity connection or cursor changed during fetch")
    expected = {}
    for sample in samples:
        if sample.series_type.value not in CORE:
            continue
        if not sample.period or sample.user_id != user_id or sample.user_connection_id != state.connection_id:
            raise ConflictError("Invalid daily activity scope")
        key = (sample.period.start.date(), sample.series_type.value)
        expected[key] = (sample.period.start, round(Decimal(str(sample.value)), SERIES_VALUE_SCALE))

    today = now.astimezone(timezone.utc).date()
    audit_days = {today - timedelta(days=i) for i in range(1, window + 1)}
    days = audit_days | {key[0] for key in expected}
    before = _stored(db, user_id, days)
    extra = sum(key[0] in audit_days and key not in expected for key in before)
    if extra:
        # Never erase a stored day on the strength of an empty reply.
        alert("absent_at_provider", extra)
        raise ConflictError("Provider audit omitted a stored daily total")
    changed = 0
    for key, (start, value) in expected.items():
        old = before.get(key)
        if old is not None and old.start != start:
            alert("local_midnight_changed")
            raise ConflictError("Daily activity changed its time zone")
        if old and old.total != value and key[0] < today:
            changed += 1
    recovered = sum(key not in before and key[0] < state.succeeded.date() for key in expected) if state.succeeded else 0
    if samples:
        timeseries_service.bulk_create_samples(db, samples)
    after = _stored(db, user_id, days)
    if any(key not in after or (after[key].start, after[key].total) != pair for key, pair in expected.items()):
        alert("write_mismatch")
        raise ConflictError("Daily activity verification failed")
    repo.acknowledge(db, state, modified, now, window)
    db.commit()
    if changed:
        alert("revised_totals", changed)
    if recovered:
        alert("recovered_totals", recovered)
    logger.info(
        "Withings activity checked",
        provider=PROVIDER,
        action="activity_verified",
        audit_days=window,
        verified=len(expected),
        revised=changed,
    )
    return len(samples)
