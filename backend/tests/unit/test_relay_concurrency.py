"""Relay races found by the 03-12 stress test, on a real PostgreSQL."""

import asyncio
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text
from sqlalchemy.ext.asyncio import create_async_engine

from app.core import schema_once
from app.domain.services import business_relay as relay
from tests.unit.test_business_relay import _op, _org_ops, _ready
from tests.unit.test_qa_business_ledger import engine, _seed  # noqa: F401


async def _account(engine, devices):
    org, owner, branch, _ = await _seed(engine, f"race-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    ids = [uuid4() for _ in range(devices)]
    async with engine.begin() as conn:
        for rid in ids:
            await relay.register(conn, org=org, user=owner, session=None, replica_id=rid)
    return org, owner, branch, ids


@pytest.mark.asyncio
async def test_the_first_two_operations_of_a_new_account_both_get_a_number(engine):
    org, owner, branch, (a, b) = await _account(engine, 2)

    async def push(rid):
        async with engine.begin() as conn:
            return await relay.push(conn, org=org, user=owner, replica_id=rid, items=[_op(branch)])

    got = await asyncio.gather(push(a), push(b))
    assert sorted(g[0]["seq"] for g in got) == [1, 2]


@pytest.mark.asyncio
async def test_two_devices_acknowledging_at_once_leave_nothing_behind(engine):
    org, owner, branch, (a, b, c) = await _account(engine, 3)
    x = _op(branch)
    async with engine.begin() as conn:
        await relay.push(conn, org=org, user=owner, replica_id=a, items=[x])

    async def ack(rid):
        async with engine.begin() as conn:
            await relay.ack(conn, org=org, user=owner, replica_id=rid, op_ids=[UUID(x["id"])])

    async with engine.connect() as first:
        tx = await first.begin()
        await relay.ack(first, org=org, user=owner, replica_id=b, op_ids=[UUID(x["id"])])
        second = asyncio.create_task(ack(c))  # same moment, still uncommitted
        await asyncio.sleep(0.3)
        await tx.commit()
        await second
    async with engine.connect() as conn:
        assert await _org_ops(conn, org) == 0


@pytest.mark.asyncio
async def test_delivered_leftovers_go_but_waiting_operations_stay(engine):
    org, owner, branch, (a, b) = await _account(engine, 2)
    left, waiting = _op(branch), _op(branch)
    async with engine.begin() as conn:
        await relay.push(conn, org=org, user=owner, replica_id=a, items=[left, waiting])
        # A leftover of the old race: delivered (no inbox row) but not deleted.
        await conn.execute(text("DELETE FROM business_relay_inbox WHERE op_id = :i"), {"i": UUID(left["id"])})
        await conn.execute(text("UPDATE business_relay_ops SET created_us = created_us - 7200000000"
                                " WHERE organization_id = :o"), {"o": org})
        await relay.purge_expired(conn)
        kept = (await conn.execute(text("SELECT id FROM business_relay_ops WHERE organization_id = :o"),
                                   {"o": org})).scalars().all()
    # Device b still waits for the other one: it stays until delivered or 90 days.
    assert kept == [UUID(waiting["id"])]


@pytest.mark.asyncio
async def test_table_setup_never_needs_a_second_pooled_connection(engine):
    tight = create_async_engine(engine.url, pool_size=1, max_overflow=0, pool_timeout=2)
    installed = []

    async def install(conn):
        installed.append(await conn.scalar(text("SELECT 1")))

    try:
        async with tight.connect() as held:  # the request's connection: the pool is now empty
            await asyncio.wait_for(schema_once.ensure(f"t-{uuid4().hex}", held, install), 10)
    finally:
        await tight.dispose()
    assert installed == [1]


# Personal: the same acknowledgement race (fixed the same way).
from app.domain.services import personal_relay as prelay  # noqa: E402
from tests.unit.test_personal_relay import _devices, _op as _pop, _ops as _pops, _user  # noqa: E402


@pytest.mark.asyncio
async def test_personal_devices_acknowledging_at_once_leave_nothing_behind(engine):
    user = await _user(engine)
    a, b, c = uuid4(), uuid4(), uuid4()
    x = _pop("race")
    async with engine.begin() as conn:
        await _devices(conn, user, a, b, c)
        await prelay.push(conn, user=user, replica_id=a, items=[x])

    async def ack(rid):
        async with engine.begin() as conn:
            await prelay.ack(conn, user=user, replica_id=rid, op_ids=[UUID(x["id"])])

    async with engine.connect() as first:
        tx = await first.begin()
        await prelay.ack(first, user=user, replica_id=b, op_ids=[UUID(x["id"])])
        second = asyncio.create_task(ack(c))  # same moment, still uncommitted
        await asyncio.sleep(0.3)
        await tx.commit()
        await second
    async with engine.connect() as conn:
        assert await _pops(conn, user) == 0
        # A resend of the same operation still gets its original number.
        again = await prelay.push(conn, user=user, replica_id=a, items=[x])
        assert again[0]["seq"] == 1


@pytest.mark.asyncio
async def test_personal_delivered_leftovers_go_but_waiting_operations_stay(engine):
    user = await _user(engine)
    a, b = uuid4(), uuid4()
    left, waiting = _pop("left"), _pop("waiting")
    async with engine.begin() as conn:
        await _devices(conn, user, a, b)
        await prelay.push(conn, user=user, replica_id=a, items=[left, waiting])
        await conn.execute(text("DELETE FROM personal_relay_inbox WHERE op_id = :i"), {"i": UUID(left["id"])})
        await conn.execute(text("UPDATE personal_relay_ops SET created_us = created_us - 7200000000"
                                " WHERE user_id = :u"), {"u": user})
        await prelay.purge_expired(conn)
        kept = (await conn.execute(text("SELECT id FROM personal_relay_ops WHERE user_id = :u"),
                                   {"u": user})).scalars().all()
    assert kept == [UUID(waiting["id"])]


@pytest.mark.asyncio
async def test_a_new_device_registering_twice_at_once_is_registered_once(engine):
    """Admin monitor 10-12: the second of two simultaneous first registrations
    hit the primary key and answered 500."""
    org, owner, _, _ = await _account(engine, 1)
    user = await _user(engine)
    for register, kw in ((relay.register, dict(org=org, user=owner)), (prelay.register, dict(user=user))):
        rid = uuid4()

        async def one():
            async with engine.begin() as conn:
                return await register(conn, session=None, replica_id=rid, **kw)

        async with engine.connect() as first:
            tx = await first.begin()
            a = await register(first, session=None, replica_id=rid, **kw)
            second = asyncio.create_task(one())  # same moment, first not committed yet
            await asyncio.sleep(0.3)
            await tx.commit()
            b = await second
        assert a["replica_id"] == b["replica_id"] == str(rid)
        assert a["resync_required"] == b["resync_required"]
