from datetime import date, datetime
from uuid import UUID

from sqlalchemy import BigInteger, ForeignKey
from sqlalchemy.orm import Mapped, mapped_column

from app.database import BaseDbModel


class ActivitySyncState(BaseDbModel):
    """Successful live pulls only. The provider cursor is not a measurement date."""

    __tablename__ = "activity_sync_state"

    connection_id: Mapped[UUID] = mapped_column(ForeignKey("user_connection.id", ondelete="CASCADE"), primary_key=True)
    last_modified: Mapped[int | None] = mapped_column(BigInteger)
    daily_checked: Mapped[date | None]
    weekly_checked: Mapped[date | None]
    succeeded_at: Mapped[datetime]
