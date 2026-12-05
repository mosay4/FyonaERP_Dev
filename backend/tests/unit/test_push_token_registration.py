"""Push token registration (owner, 05-12 e): two registrations of the same
phone at the same instant stored the token twice and every later
registration answered HTTP 500. Runs on the real PostgreSQL of the test run."""
import asyncio
import os
import uuid

import pytest
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.core.auth2_schema import DEVICE_TOKEN_DEDUPE_SQL
from app.domain.entities.push_entities import DeviceToken
from app.domain.services import push_service

URL = os.environ.get("DATABASE_URL", "")
pytestmark = pytest.mark.skipif(not URL.startswith("postgresql"), reason="needs PostgreSQL")


@pytest.fixture
async def factory():
    engine = create_async_engine(URL)
    async with engine.begin() as conn:
        await conn.execute(sa.text("DROP TABLE IF EXISTS device_tokens"))
    yield engine
    async with engine.begin() as conn:
        await conn.execute(sa.text("DROP TABLE IF EXISTS device_tokens"))
    await engine.dispose()


async def _legacy_table(engine):
    # The production table as it was: no unique key.
    async with engine.begin() as conn:
        await conn.execute(sa.text(
            "CREATE TABLE device_tokens (id uuid PRIMARY KEY, user_id uuid NOT NULL, "
            "token varchar(500) NOT NULL, platform varchar(30), is_active boolean, "
            "created_at timestamptz, updated_at timestamptz)"))


async def _rows(engine, user):
    async with engine.connect() as conn:
        return (await conn.execute(sa.text(
            "SELECT token, is_active FROM device_tokens WHERE user_id = :u"), {"u": user})).all()


async def test_doubled_rows_are_merged_and_the_key_installed(factory):
    await _legacy_table(factory)
    user, other = uuid.uuid4(), uuid.uuid4()
    async with factory.begin() as conn:
        for i, (u, active) in enumerate([(user, True), (user, True), (user, False), (other, True)]):
            await conn.execute(sa.text(
                "INSERT INTO device_tokens VALUES (:id, :u, 'tok-ios-1', 'ios', :a, "
                "now() + make_interval(secs => :i), now())"),
                {"id": uuid.uuid4(), "u": u, "a": active, "i": i})
        await conn.execute(sa.text(DEVICE_TOKEN_DEDUPE_SQL))
        await conn.execute(sa.text(
            "CREATE UNIQUE INDEX IF NOT EXISTS ux_device_tokens_user_token ON device_tokens (user_id, token)"))
    assert await _rows(factory, user) == [("tok-ios-1", True)]
    assert await _rows(factory, other) == [("tok-ios-1", True)]  # another account keeps its row


async def test_same_phone_registers_twice_at_once(factory):
    async with factory.begin() as conn:
        await conn.run_sync(DeviceToken.__table__.create)
    sessions = async_sessionmaker(factory, expire_on_commit=False)
    user = uuid.uuid4()

    async def register():
        async with sessions() as db:
            await push_service.register_token(db, user_id=user, token="tok-ios-2", platform="ios")

    for _ in range(3):
        await asyncio.gather(*(register() for _ in range(6)))  # never raises
    assert await _rows(factory, user) == [("tok-ios-2", True)]
    sent = []
    async with sessions() as db:
        tokens = [r.token for r in (await db.execute(sa.select(DeviceToken))).scalars()]
    sent.extend(dict.fromkeys(tokens))
    assert sent == ["tok-ios-2"]  # one row: one push


async def test_sign_out_on_a_shared_phone_deactivates_every_row(factory):
    async with factory.begin() as conn:
        await conn.run_sync(DeviceToken.__table__.create)
    sessions = async_sessionmaker(factory, expire_on_commit=False)
    a, b = uuid.uuid4(), uuid.uuid4()
    async with sessions() as db:
        await push_service.register_token(db, user_id=a, token="tok-shared", platform="android")
        await push_service.register_token(db, user_id=b, token="tok-shared", platform="android")
        await push_service.unregister_token(db, token="tok-shared")  # used to raise
    assert await _rows(factory, a) == [("tok-shared", False)]
    assert await _rows(factory, b) == [("tok-shared", False)]
