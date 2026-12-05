"""OTP delivery cycle: one row per delivery step (owner, 05-12).

* otp_challenges: step_no, cycle_pos, wa_skip (persisted step state).
* otp_deliveries: step, cycle, cycle_step, result, latency_ms.
* otp_challenges.wa_error_code widened to 40 characters.
* "at most one SMS per challenge" (uq_otp_deliveries_one_sms) is replaced by
  a unique index on (challenge_id, step): the DB still refuses a duplicate
  send of the same step.

Additive except the old partial index. Fresh databases may already have the
columns/index from the models (025 create_all / 122 checkfirst), hence the
idempotent helpers.

Revision ID: 124
Revises: 123
Create Date: 2026-12-05
"""
import sqlalchemy as sa
from alembic import op

from migrations.idempotent_ops import add_column_if_missing, create_index_if_missing

revision = "124"
down_revision = "123"
branch_labels = None
depends_on = None


def upgrade() -> None:
    add_column_if_missing("otp_challenges", sa.Column(
        "step_no", sa.Integer(), nullable=False, server_default=sa.text("0")))
    add_column_if_missing("otp_challenges", sa.Column(
        "cycle_pos", sa.Integer(), nullable=False, server_default=sa.text("0")))
    add_column_if_missing("otp_challenges", sa.Column(
        "wa_skip", sa.Boolean(), nullable=False, server_default=sa.text("false")))
    add_column_if_missing("otp_deliveries", sa.Column("step", sa.Integer(), nullable=True))
    add_column_if_missing("otp_deliveries", sa.Column("cycle", sa.Integer(), nullable=True))
    add_column_if_missing("otp_deliveries", sa.Column("cycle_step", sa.Integer(), nullable=True))
    add_column_if_missing("otp_deliveries", sa.Column("result", sa.String(20), nullable=True))
    add_column_if_missing("otp_deliveries", sa.Column("latency_ms", sa.Integer(), nullable=True))
    if op.get_bind().dialect.name == "postgresql":
        # Provider error codes such as «smsto_wa_not_configured» exceed 20.
        op.execute("ALTER TABLE otp_challenges ALTER COLUMN wa_error_code TYPE VARCHAR(40)")
    op.execute("DROP INDEX IF EXISTS uq_otp_deliveries_one_sms")
    create_index_if_missing("uq_otp_deliveries_challenge_step", "otp_deliveries",
                            ["challenge_id", "step"], unique=True)


def downgrade() -> None:
    op.execute("DROP INDEX IF EXISTS uq_otp_deliveries_challenge_step")
    for col in ("latency_ms", "result", "cycle_step", "cycle", "step"):
        op.drop_column("otp_deliveries", col)
    for col in ("wa_skip", "cycle_pos", "step_no"):
        op.drop_column("otp_challenges", col)
    # The old guard only holds when no challenge has two SMS rows any more.
    op.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS uq_otp_deliveries_one_sms "
        "ON otp_deliveries (challenge_id) WHERE channel = 'sms'")
