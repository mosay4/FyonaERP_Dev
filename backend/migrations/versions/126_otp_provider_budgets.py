"""OTP budgets per provider (owner, 05-12 c).

otp_budgets.channel becomes VARCHAR(40) so a provider budget can be stored as
"p:<provider name>" next to the sms / whatsapp / global rows. Widening only.

Revision ID: 126
Revises: 125
Create Date: 2026-12-05
"""
from alembic import op

revision = "126"
down_revision = "125"
branch_labels = None
depends_on = None


def upgrade() -> None:
    # SQLite does not enforce VARCHAR length: Postgres only (as in 124).
    if op.get_bind().dialect.name == "postgresql":
        op.execute("ALTER TABLE otp_budgets ALTER COLUMN channel TYPE VARCHAR(40)")


def downgrade() -> None:
    op.execute("DELETE FROM otp_budgets WHERE channel LIKE 'p:%'")
    if op.get_bind().dialect.name == "postgresql":
        op.execute("ALTER TABLE otp_budgets ALTER COLUMN channel TYPE VARCHAR(12)")
