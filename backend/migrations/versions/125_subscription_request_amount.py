"""Bank-transfer subscription requests keep the expected amount (owner, 05-12).

* subscription_requests.amount: the plan price with the discount that was
  active when the customer submitted the request.
* subscription_requests.discount_percent: that discount (null = none).

Used as the default approval / invoice amount, so a bank transfer gets the
same discount as Stripe. Additive and idempotent.

Revision ID: 125
Revises: 124
Create Date: 2026-12-05
"""
import sqlalchemy as sa

from migrations.idempotent_ops import add_column_if_missing

revision = "125"
down_revision = "124"
branch_labels = None
depends_on = None


def upgrade() -> None:
    add_column_if_missing("subscription_requests", sa.Column("amount", sa.Numeric(12, 2), nullable=True))
    add_column_if_missing("subscription_requests", sa.Column("discount_percent", sa.Integer(), nullable=True))


def downgrade() -> None:
    from alembic import op

    op.drop_column("subscription_requests", "discount_percent")
    op.drop_column("subscription_requests", "amount")
