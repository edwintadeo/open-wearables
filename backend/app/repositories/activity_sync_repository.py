"""Short, per-connection transactions for live daily activity pulls."""

from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from typing import NamedTuple
from uuid import UUID

from sqlalchemy import Date, Interval, cast, func, select

from app.database import DbSession
from app.models import ActivitySyncState, DataSource, SeriesAggregate, SeriesTypeDefinition, UserConnection
from app.schemas.auth import ConnectionStatus
from app.schemas.enums import ComputedBy, PeriodKind
from app.utils.exceptions import ConflictError


class ActivityCheckpoint(NamedTuple):
    connection_id: UUID
    external_id: str | None
    modified: int | None
    daily: date | None
    weekly: date | None
    succeeded: datetime | None


class StoredDay(NamedTuple):
    day: date
    code: str
    start: datetime
    total: Decimal | None
    count: int


def checkpoint(db: DbSession, user_id: UUID, provider: str, *, lock: bool = False) -> ActivityCheckpoint:
    # Select columns (not cached ORM objects). The connection serializes even two first pulls.
    stmt = select(UserConnection.id, UserConnection.provider_user_id).where(
        UserConnection.user_id == user_id,
        UserConnection.provider == provider,
        UserConnection.status == ConnectionStatus.ACTIVE,
    )
    row = db.execute(stmt.with_for_update() if lock else stmt).one_or_none()
    if not row:
        raise ConflictError("Activity connection is no longer active")
    state = db.get(ActivitySyncState, row.id, populate_existing=True)
    if state is None:
        return ActivityCheckpoint(row.id, row.provider_user_id, None, None, None, None)
    return ActivityCheckpoint(
        row.id, row.provider_user_id, state.last_modified, state.daily_checked, state.weekly_checked, state.succeeded_at
    )


def acknowledge(db: DbSession, previous: ActivityCheckpoint, modified: int | None, now: datetime, window: int) -> None:
    state = db.get(ActivitySyncState, previous.connection_id)
    if state is None:
        state = ActivitySyncState(connection_id=previous.connection_id)
        db.add(state)
    state.last_modified = modified
    state.succeeded_at = now
    if window >= 7:
        state.daily_checked = now.date()
    if window >= 30:
        state.weekly_checked = now.date()
    db.flush()


def overdue_count(db: DbSession, provider: str, cutoff: datetime) -> int:
    return (
        db.scalar(
            select(func.count())
            .select_from(UserConnection)
            .outerjoin(ActivitySyncState, ActivitySyncState.connection_id == UserConnection.id)
            .where(
                UserConnection.provider == provider,
                UserConnection.status == ConnectionStatus.ACTIVE,
                func.coalesce(ActivitySyncState.succeeded_at, UserConnection.last_synced_at, UserConnection.created_at)
                < cutoff,
            )
        )
        or 0
    )


def stored_days(db: DbSession, user_id: UUID, provider: str, codes: set[str], days: set[date]) -> list[StoredDay]:
    """Provider totals only; rollups and intraday samples are never added to them."""
    if not days:
        return []
    a = SeriesAggregate
    midnight = datetime.min.time()
    local = cast(func.timezone("UTC", a.period_start) + cast(a.zone_offset, Interval), Date)
    stmt = (
        select(local, SeriesTypeDefinition.code, a.period_start, a.sum, a.count)
        .join(DataSource, DataSource.id == a.data_source_id)
        .join(SeriesTypeDefinition, SeriesTypeDefinition.id == a.series_type_definition_id)
        .where(
            DataSource.user_id == user_id,
            DataSource.provider == provider,
            DataSource.source == provider,
            a.period_kind == PeriodKind.DAY,
            a.computed_by == ComputedBy.PROVIDER,
            SeriesTypeDefinition.code.in_(codes),
            a.period_start >= datetime.combine(min(days), midnight, timezone.utc) - timedelta(days=1),
            a.period_start < datetime.combine(max(days), midnight, timezone.utc) + timedelta(days=2),
            local.in_(days),
        )
    )
    result: list[StoredDay] = []
    for day, code, start, total, count in db.execute(stmt):
        if not isinstance(day, date):
            raise ConflictError("Invalid local activity date")
        result.append(StoredDay(day, code, start, total, count))
    return result
