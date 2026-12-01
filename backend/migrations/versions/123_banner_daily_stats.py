"""Banner daily counters per section/platform (aggregates, no user ids).

Revision ID: 123
Revises: 122
"""
import sqlalchemy as sa
from alembic import op
from sqlalchemy.dialects import postgresql

revision = "123"
down_revision = "122"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "banner_daily_stats",
        sa.Column("id", postgresql.UUID(as_uuid=True), primary_key=True),
        sa.Column("banner_id", sa.String(64), nullable=False),
        sa.Column("day", sa.Date(), nullable=False),
        sa.Column("section", sa.String(16), nullable=False, server_default="personal"),
        sa.Column("platform", sa.String(16), nullable=False, server_default="other"),
        sa.Column("views", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("clicks", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("watch_seconds", sa.BigInteger(), nullable=False, server_default="0"),
        sa.UniqueConstraint("banner_id", "day", "section", "platform",
                            name="uq_banner_daily_stats_key"),
    )
    op.create_index("ix_banner_daily_stats_banner_id", "banner_daily_stats", ["banner_id"])
    op.create_index("ix_banner_daily_stats_day", "banner_daily_stats", ["day"])


def downgrade() -> None:
    op.drop_index("ix_banner_daily_stats_day", table_name="banner_daily_stats")
    op.drop_index("ix_banner_daily_stats_banner_id", table_name="banner_daily_stats")
    op.drop_table("banner_daily_stats")
