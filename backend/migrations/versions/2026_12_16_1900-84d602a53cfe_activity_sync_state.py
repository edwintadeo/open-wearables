"""Per-connection high-water mark and successful activity checks."""

import sqlalchemy as sa
from alembic import op

revision = "84d602a53cfe"
down_revision = "56739737c41a"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "activity_sync_state",
        sa.Column(
            "connection_id", sa.Uuid(), sa.ForeignKey("user_connection.id", ondelete="CASCADE"), primary_key=True
        ),
        sa.Column("last_modified", sa.BigInteger()),
        sa.Column("daily_checked", sa.Date()),
        sa.Column("weekly_checked", sa.Date()),
        sa.Column("succeeded_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False, server_default=sa.func.now()),
    )


def downgrade() -> None:
    op.drop_table("activity_sync_state")
