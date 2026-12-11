"""Computer edition: a computer is verified once by a code (owner, 11-12).

Revision ID: 129
Revises: 128
Create Date: 2026-12-11
"""
import sqlalchemy as sa
from alembic import op

revision = "129"
down_revision = "128"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("auth_devices", sa.Column("desktop_verified_at", sa.DateTime(timezone=True), nullable=True))


def downgrade() -> None:
    op.drop_column("auth_devices", "desktop_verified_at")
