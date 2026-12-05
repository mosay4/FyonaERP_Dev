"""One push row per (user, device token) (owner, 05-12 e).

Two registrations of the same phone at the same instant stored the token
twice; every later registration then failed with HTTP 500.

Revision ID: 128
Revises: 127
Create Date: 2026-12-05
"""
import sqlalchemy as sa
from alembic import op

revision = "128"
down_revision = "127"
branch_labels = None
depends_on = None


def upgrade() -> None:
    from app.core.auth2_schema import DEVICE_TOKEN_DEDUPE_SQL
    op.execute(sa.text(DEVICE_TOKEN_DEDUPE_SQL))
    op.execute(sa.text("CREATE UNIQUE INDEX IF NOT EXISTS ux_device_tokens_user_token "
                       "ON device_tokens (user_id, token)"))


def downgrade() -> None:
    op.execute(sa.text("DROP INDEX IF EXISTS ux_device_tokens_user_token"))
