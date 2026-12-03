"""Relay long poll wake-ups (owner, 03-12): a waiting device is woken by the
write that gives it work, not by reading the database every second; with
no Redis it is the old one-second polling."""
import asyncio
import os
import shutil
import subprocess
import tempfile
import time
from uuid import uuid4

import pytest
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.v1 import business_relay as api
from app.core import redis as core_redis
from app.core import relay_wake
from app.domain.services import business_relay as relay
from tests.unit.test_qa_business_ledger import engine, _seed  # noqa: F401


def _data(resp):
    return resp.get("data", resp) if isinstance(resp, dict) else resp


async def _reset_redis():
    try:
        await core_redis.close_redis()
    except Exception:
        core_redis._redis = core_redis._pool = None


@pytest.mark.asyncio
async def test_without_redis_it_is_the_old_polling_and_local_wake_still_works():
    await _reset_redis()
    with relay_wake.listen("b:test") as ev:
        await asyncio.sleep(0.2)
        assert relay_wake.recheck() == relay_wake.RECHECK_DOWN == 1.0
        await relay_wake.notify("b:test")
        assert await relay_wake.sleep(ev, 1) is True
    assert relay_wake.waiting() == 0


@pytest.mark.asyncio
async def test_a_waiting_pull_returns_as_soon_as_another_device_pushes(engine, monkeypatch):  # noqa: F811
    await _reset_redis()
    # Only the wake-up can answer early: the fallback polling is pushed out.
    monkeypatch.setattr(relay_wake, "RECHECK_DOWN", 30.0)
    org, owner, branch, _ = await _seed(engine, f"wake-{uuid4().hex[:20]}@example.test")
    a, c = uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.install(conn)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=a)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=c)
        # c already holds the copy (no resync pending): it simply waits.
        await relay.snapshot_applied(conn, org=org, user=owner, replica_id=c)

    async def pull():
        async with AsyncSession(engine) as db:
            return _data(await api.pull(api.PullBody(replica_id=c, wait=20), org_id=str(org),
                                        user_id=owner, db=db))

    started = time.monotonic()
    waiting = asyncio.create_task(pull())
    await asyncio.sleep(0.4)
    assert not waiting.done()
    async with AsyncSession(engine) as db:
        await api.push(api.PushBody(replica_id=a, items=[api.PushItem(
            id=uuid4(), branch_id=branch, kind="ops", payload={"changes": "sale"})]),
            org_id=str(org), user_id=owner, db=db)
    got = await asyncio.wait_for(waiting, 5)
    assert [i["kind"] for i in got["items"]] == ["ops"]
    assert time.monotonic() - started < 2.0, "woken by the push, not by the 30 s fallback"


@pytest.mark.asyncio
async def test_a_wake_published_by_another_server_process_arrives_through_redis():
    if not shutil.which("redis-server"):
        pytest.skip("redis-server is not installed")
    tmp = tempfile.mkdtemp(prefix="fyona-wake-")
    sock = os.path.join(tmp, "r.sock")
    proc = subprocess.Popen(["redis-server", "--port", "0", "--unixsocket", sock, "--save", "", "--appendonly", "no"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    old = core_redis.settings.REDIS_URL
    try:
        for _ in range(50):
            if os.path.exists(sock):
                break
            await asyncio.sleep(0.05)
        await _reset_redis()
        object.__setattr__(core_redis.settings, "REDIS_URL", f"unix://{sock}")
        with relay_wake.listen("p:someone") as ev:
            for _ in range(60):
                if relay_wake.live():
                    break
                await asyncio.sleep(0.05)
            assert relay_wake.live() and relay_wake.recheck() == relay_wake.RECHECK_LIVE
            # Another process: its own client, publishing on the channel.
            from redis.asyncio import Redis
            other = Redis(unix_socket_path=sock)
            await other.publish(relay_wake.CHANNEL, '["p:someone"]')
            await other.aclose()
            assert await relay_wake.sleep(ev, 2) is True
    finally:
        object.__setattr__(core_redis.settings, "REDIS_URL", old)
        await _reset_redis()
        proc.terminate()
        proc.wait(5)
        shutil.rmtree(tmp, ignore_errors=True)
