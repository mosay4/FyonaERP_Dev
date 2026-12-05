"""Auth v2 on real PostgreSQL (disposable fixture socket only):
schema installer on an existing users table, row locks + the SMS guard."""

import asyncio
import os

import pytest
import pytest_asyncio
from sqlalchemy import URL, func, select, text
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.domain.services import local_business_cutover as cutover

from tests.unit.auth2_support import FakeProvider


@pytest_asyncio.fixture
async def pg():
    socket = os.environ.get("FYONA_TEST_CUTOVER_SOCKET")
    if socket is None:
        pytest.skip("A disposable PostgreSQL fixture socket is required")
    if not cutover.SOCKET_PATH.fullmatch(socket):
        pytest.fail("Refusing to connect to a non-fixture database")
    db = create_async_engine(URL.create(
        "postgresql+asyncpg", username="root", database=cutover.FIXTURE_DB,
        query={"host": socket}))
    try:
        from app.domain.entities import auth2_entities as m
        from app.domain.entities.auth_entities import Organization, User

        tables = [Organization.__table__, User.__table__, m.AuthIdentity.__table__,
                  m.AuthDevice.__table__, m.AuthDeviceNonce.__table__, m.OtpChallenge.__table__,
                  m.OtpDelivery.__table__, m.OtpEvent.__table__, m.OtpBudget.__table__,
                  m.PrimaryTransfer.__table__]
        async with db.begin() as conn:
            await cutover._require_socket(conn, socket)
            await conn.run_sync(lambda c: [t.create(c, checkfirst=True) for t in tables])
        yield db
    finally:
        await db.dispose()


async def test_installer_adds_columns_and_tables_idempotently(pg):
    from app.core import auth2_schema

    async with pg.begin() as conn:
        for t in ("auth_primary_transfers", "otp_budgets", "otp_events", "otp_deliveries",
                  "otp_challenges", "auth_device_nonces", "auth_devices", "auth_identities"):
            await conn.execute(text(f"DROP TABLE IF EXISTS {t} CASCADE"))
        await conn.execute(text("DROP INDEX IF EXISTS ix_users_phone_e164"))
        await conn.execute(text("ALTER TABLE users DROP COLUMN IF EXISTS phone_e164"))
        await conn.execute(text("ALTER TABLE users DROP COLUMN IF EXISTS phone_verified_at"))
    await auth2_schema.install(pg)
    await auth2_schema.install(pg)
    async with pg.connect() as conn:
        cols = set((await conn.execute(text(
            "SELECT column_name FROM information_schema.columns WHERE table_name='users'"
        ))).scalars())
        assert {"phone_e164", "phone_verified_at"} <= cols
        for t in ("otp_challenges", "otp_deliveries", "auth_devices", "auth_identities"):
            assert await conn.scalar(text(f"SELECT to_regclass('public.{t}') IS NOT NULL"))
        idx = await conn.scalar(text(
            "SELECT indexdef FROM pg_indexes WHERE indexname='uq_otp_deliveries_challenge_step'"))
        assert "UNIQUE" in idx and "step" in idx
        assert not await conn.scalar(text(
            "SELECT 1 FROM pg_indexes WHERE indexname='uq_otp_deliveries_one_sms'"))
        cols = set((await conn.execute(text(
            "SELECT column_name FROM information_schema.columns "
            "WHERE table_name='otp_deliveries'"))).scalars())
        assert {"step", "cycle", "cycle_step", "result", "latency_ms"} <= cols


async def test_parallel_fallbacks_send_one_sms_on_postgres(pg, monkeypatch):
    from app.domain.entities.auth2_entities import OtpDelivery
    from app.domain.services.otp import engine, providers
    from app.domain.services.otp.providers import SendResult

    factory = async_sessionmaker(pg, expire_on_commit=False)
    wa = FakeProvider("whatsapp", "whatsapp_cloud")
    sms = FakeProvider("sms", "smsto")
    wa.results = [SendResult(ok=False, error_code="131026", permanent=True)] * 2
    providers.register(wa)
    providers.register(sms)
    monkeypatch.setattr(engine, "session_factory", factory)
    monkeypatch.setattr(engine, "kick_enabled", False)
    try:
        async with factory() as db:
            ch = await engine.start(db, purpose="signup", phone_e164="+966501234567",
                                    ip="192.0.2.10", device_id="dev-pg0000000000",
                                    country="SA")
            await db.commit()
            cid = ch.id

        # Many processors at once (SKIP LOCKED + step claims): WhatsApp,
        # WhatsApp retry, one SMS — each step sent exactly once.
        await asyncio.gather(*(engine.process(cid) for _ in range(5)))
        await asyncio.gather(*(engine.process(cid) for _ in range(10)))
        async with factory() as db:
            n = (await db.execute(select(func.count()).select_from(OtpDelivery).where(
                OtpDelivery.challenge_id == cid, OtpDelivery.channel == "sms"))).scalar()
            steps = (await db.execute(select(OtpDelivery.step).where(
                OtpDelivery.challenge_id == cid).order_by(OtpDelivery.step))).scalars().all()
            ch = await engine.get(db, cid)
        assert len(wa.sent) == 2 and steps == [1, 2, 3]
        assert len(sms.sent) == 1 and n == 1 and ch.sms_sent
    finally:
        providers.reset_defaults()


async def test_full_cycle_under_parallel_processors_on_postgres(pg, monkeypatch):
    """Row locks keep the whole new-device cycle intact while 4 processors and
    the worker race on every tick: WA, WA, SMS twice, never two in flight,
    no step lost (SQLite has no row locks; this is the real guarantee)."""
    from app.domain.entities.auth2_entities import OtpDelivery
    from app.domain.services.otp import engine, providers
    from tests.unit.auth2_support import Clock

    factory = async_sessionmaker(pg, expire_on_commit=False)
    wa = FakeProvider("whatsapp", "whatsapp_cloud")
    sms = FakeProvider("sms", "smsto")
    providers.register(wa)
    providers.register(sms)
    clock = Clock()
    monkeypatch.setattr(engine, "utcnow", clock)
    monkeypatch.setattr(engine, "session_factory", factory)
    monkeypatch.setattr(engine, "kick_enabled", False)
    try:
        async with factory() as db:
            ch = await engine.start(db, purpose="new_device", phone_e164="+966501234599",
                                    ip="192.0.2.11", device_id="dev-pg0000000001",
                                    country="SA")
            await db.commit()
            cid = ch.id
        for _ in range(300):
            clock.advance(1)
            await asyncio.gather(*(engine.process(cid) for _ in range(4)), engine.run_due())
            async with factory() as db:
                open_rows = (await db.execute(select(func.count()).select_from(OtpDelivery)
                             .where(OtpDelivery.challenge_id == cid,
                                    OtpDelivery.result.is_(None)))).scalar()
            assert open_rows <= 1
        async with factory() as db:
            rows = (await db.execute(select(OtpDelivery).where(
                OtpDelivery.challenge_id == cid).order_by(OtpDelivery.step))).scalars().all()
        assert [r.channel for r in rows] == ["whatsapp", "whatsapp", "sms"] * 2
        # run_due() also serves challenges left by earlier tests in this
        # database: count only the messages to this test's number.
        mine = "+966501234599"
        assert sum(m["to"] == mine for m in wa.sent) == 4
        assert sum(m["to"] == mine for m in sms.sent) == 2
    finally:
        providers.reset_defaults()


async def test_provider_code_accepted_once_under_parallel_attempts(pg, monkeypatch):
    """Owner 04-12: a code the provider makes and confirms (SMS.to Verify
    WhatsApp). Even a provider that would say "yes" every time is asked
    under FYONA's row lock: one success, the rest already used."""
    from app.domain.services.otp import engine, providers
    from app.domain.services.otp.engine import OtpError

    factory = async_sessionmaker(pg, expire_on_commit=False)

    class ConfirmingWhatsApp(FakeProvider):
        asked = 0

        async def check_external(self, message_id, code):
            ConfirmingWhatsApp.asked += 1
            await asyncio.sleep(0.05)  # widen the race
            return message_id == "whatsapp_cloud-msg-1" and code == "735102"

    wa = ConfirmingWhatsApp("whatsapp", "whatsapp_cloud")
    providers.register(wa)
    providers.register(FakeProvider("sms", "smsto"))
    monkeypatch.setattr(engine, "session_factory", factory)
    monkeypatch.setattr(engine, "kick_enabled", False)
    try:
        async with factory() as db:
            ch = await engine.start(db, purpose="signup", phone_e164="+447700900123",
                                    ip="192.0.2.11", device_id="dev-pg0000000001",
                                    country="GB")
            await db.commit()
            cid = ch.id
        await engine.process(cid)

        async def attempt():
            async with factory() as db:
                try:
                    await engine.verify(db, cid, "735102", purposes=["signup"])
                    await db.commit()
                    return "ok"
                except OtpError as exc:
                    await db.rollback()
                    return exc.code

        results = await asyncio.gather(*(attempt() for _ in range(6)))
        assert results.count("ok") == 1
        assert set(results) - {"ok"} == {"otp_already_used"}
        assert ConfirmingWhatsApp.asked == 1, "the provider is asked once, under the lock"
    finally:
        providers.reset_defaults()
