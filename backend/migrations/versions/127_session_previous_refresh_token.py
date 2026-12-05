"""Previous refresh token of a session (owner, 05-12 d).

The token the phone presented at the last renewal stays valid until the
phone uses the new one (iPhone suspends the app before the renewal reply
arrives, so it still holds the presented token).

Revision ID: 127
Revises: 126
Create Date: 2026-12-05
"""
import sqlalchemy as sa
from alembic import op

revision = "127"
down_revision = "126"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("user_sessions", sa.Column("prev_refresh_token", sa.String(500), nullable=True))
    op.create_index("ix_user_sessions_prev_refresh_token", "user_sessions", ["prev_refresh_token"])


def downgrade() -> None:
    op.drop_index("ix_user_sessions_prev_refresh_token", table_name="user_sessions")
    op.drop_column("user_sessions", "prev_refresh_token")
