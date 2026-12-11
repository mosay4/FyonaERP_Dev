"""Auth v2 schema installer for paths that do not run Alembic.

``init_db`` (create_all) only creates missing TABLES; it never adds columns
to an existing ``users`` table. This installer is idempotent and is called
from ``init_db`` and from the QA lab's schema hook (which skips ``init_db``
on a persistent sandbox).
"""

import sqlalchemy as sa


DEVICE_TOKEN_DEDUPE_SQL = (
    "DELETE FROM device_tokens d USING device_tokens k "
    "WHERE d.user_id = k.user_id AND d.token = k.token "
    "AND (d.is_active IS NOT TRUE AND k.is_active IS TRUE "
    "OR (d.is_active IS NOT DISTINCT FROM k.is_active "
    "AND (d.created_at, d.id::text) > (k.created_at, k.id::text)))")


async def _has_table(engine, name: str) -> bool:
    async with engine.connect() as conn:
        if conn.dialect.name != "postgresql":
            return True
        return bool(await conn.scalar(
            sa.text("SELECT to_regclass(:n) IS NOT NULL"), {"n": f"public.{name}"}))


SCALE_INDEXES = (
    ("users", "ix_users_organization_id", "organization_id"),
    ("user_sessions", "ix_user_sessions_user_active", "user_id, is_active"),
    ("roles", "ix_roles_organization_id", "organization_id"),
    ("role_permissions", "ix_role_permissions_role_id", "role_id"),
    ("apple_iap_transactions", "ix_apple_iap_transactions_user_id", "user_id"),
)


async def install(engine) -> None:
    import app.domain.entities.auth_entities  # noqa: F401
    from app.domain.entities import auth2_entities as m

    tables = [
        m.AuthIdentity.__table__, m.AuthDevice.__table__, m.AuthDeviceNonce.__table__,
        m.OtpChallenge.__table__, m.OtpDelivery.__table__, m.OtpEvent.__table__,
        m.OtpBudget.__table__, m.PrimaryTransfer.__table__,
    ]
    # A plan paid on the company site for a number without an account yet.
    from app.domain.entities.payment_entities import WebPrepaidSubscription
    if await _has_table(engine, "plans"):
        tables.append(WebPrepaidSubscription.__table__)
    async with engine.begin() as conn:
        if conn.dialect.name == "postgresql":
            await conn.execute(sa.text(
                "ALTER TABLE users ADD COLUMN IF NOT EXISTS phone_e164 VARCHAR(20)"))
            await conn.execute(sa.text(
                "ALTER TABLE users ADD COLUMN IF NOT EXISTS phone_verified_at TIMESTAMPTZ"))
            await conn.execute(sa.text(
                "CREATE UNIQUE INDEX IF NOT EXISTS ix_users_phone_e164 ON users (phone_e164)"))

        def _create(sync_conn):
            for table in tables:
                table.create(bind=sync_conn, checkfirst=True)

        await conn.run_sync(_create)
        if conn.dialect.name == "postgresql":
            # OTP delivery steps (migration 124) on tables made before it.
            for stmt in (
                "ALTER TABLE otp_challenges ADD COLUMN IF NOT EXISTS step_no INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE otp_challenges ADD COLUMN IF NOT EXISTS cycle_pos INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE otp_challenges ADD COLUMN IF NOT EXISTS wa_skip BOOLEAN NOT NULL DEFAULT false",
                "ALTER TABLE otp_deliveries ADD COLUMN IF NOT EXISTS step INTEGER",
                "ALTER TABLE otp_deliveries ADD COLUMN IF NOT EXISTS cycle INTEGER",
                "ALTER TABLE otp_deliveries ADD COLUMN IF NOT EXISTS cycle_step INTEGER",
                "ALTER TABLE otp_deliveries ADD COLUMN IF NOT EXISTS result VARCHAR(20)",
                "ALTER TABLE otp_deliveries ADD COLUMN IF NOT EXISTS latency_ms INTEGER",
                "ALTER TABLE otp_challenges ALTER COLUMN wa_error_code TYPE VARCHAR(40)",
                "DROP INDEX IF EXISTS uq_otp_deliveries_one_sms",
                "CREATE UNIQUE INDEX IF NOT EXISTS uq_otp_deliveries_challenge_step "
                "ON otp_deliveries (challenge_id, step)",
                # Computer edition: one verification per computer (migration 129).
                "ALTER TABLE auth_devices ADD COLUMN IF NOT EXISTS desktop_verified_at TIMESTAMPTZ",
                # Bank-transfer expected amount + discount (migration 125).
                "ALTER TABLE IF EXISTS subscription_requests ADD COLUMN IF NOT EXISTS amount NUMERIC(12,2)",
                "ALTER TABLE IF EXISTS subscription_requests ADD COLUMN IF NOT EXISTS discount_percent INTEGER",
                # Per-provider OTP budgets "p:<provider>" (migration 126).
                "ALTER TABLE otp_budgets ALTER COLUMN channel TYPE VARCHAR(40)",
                # Previous refresh token of a session (migration 127).
                "ALTER TABLE IF EXISTS user_sessions ADD COLUMN IF NOT EXISTS prev_refresh_token VARCHAR(500)",
            ):
                await conn.execute(sa.text(stmt))
            if await conn.scalar(sa.text("SELECT to_regclass('public.user_sessions') IS NOT NULL")):
                await conn.execute(sa.text(
                    "CREATE INDEX IF NOT EXISTS ix_user_sessions_prev_refresh_token "
                    "ON user_sessions (prev_refresh_token)"))
            # One push row per (user, device token) (migration 128): two
            # registrations at the same instant used to store the token twice
            # and every later registration then failed with HTTP 500.
            if await conn.scalar(sa.text("SELECT to_regclass('public.device_tokens') IS NOT NULL")):
                await conn.execute(sa.text(DEVICE_TOKEN_DEDUPE_SQL))
                await conn.execute(sa.text(
                    "CREATE UNIQUE INDEX IF NOT EXISTS ux_device_tokens_user_token "
                    "ON device_tokens (user_id, token)"))
            # Production readiness (10-12): look-ups that grow with the
            # number of accounts had no index (found from the live scan
            # counters: users by organization 1.2 M scans, sessions by user
            # 228 k). Harmless on 36 accounts, a full table read per request
            # on 100,000. Only indexes: no data and no behaviour changes.
            for table, name, columns in SCALE_INDEXES:
                if await conn.scalar(sa.text("SELECT to_regclass(:t) IS NOT NULL"),
                                     {"t": f"public.{table}"}):
                    await conn.execute(sa.text(
                        f"CREATE INDEX IF NOT EXISTS {name} ON {table} ({columns})"))
