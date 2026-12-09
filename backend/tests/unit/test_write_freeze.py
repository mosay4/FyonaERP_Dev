"""Recovery switch (prompt 10, 08-12): temporary write freeze + retired server."""
import pytest
from fastapi import FastAPI
from httpx import ASGITransport, AsyncClient

from app.core import asgi_layers, write_freeze


@pytest.fixture(autouse=True)
def freeze_file(tmp_path, monkeypatch):
    monkeypatch.setenv("FYONA_WRITE_FREEZE_FILE", str(tmp_path / "write-freeze.json"))
    monkeypatch.setenv("FYONA_MACHINE_ID_FILE", str(tmp_path / "machine-id"))
    monkeypatch.delenv("STATE_DIRECTORY", raising=False)
    monkeypatch.delenv("FYONA_WRITE_FREEZE_OWNER_CHECK", raising=False)
    write_freeze._cache = (-1.0, None)
    write_freeze._verified = False
    yield
    write_freeze._verified = False


def app():
    a = FastAPI()

    @a.post("/api/v1/business/relay/push")
    async def push():
        return {"ok": True}

    @a.get("/api/v1/business/relay/pull")
    async def pull():
        return {"ok": True}

    @a.post("/api/v1/admin/maintenance/write-freeze")
    async def admin():
        return {"ok": True}

    @a.post("/api/v1/auth2/login")
    async def login():
        return {"ok": True}

    a.add_middleware(asgi_layers.guard(write_freeze.guard))
    return a


async def call(method, path):
    async with AsyncClient(transport=ASGITransport(app=app()), base_url="http://t") as c:
        return await c.request(method, path)


@pytest.mark.asyncio
async def test_freeze_refuses_writes_like_an_unreachable_server():
    assert (await call("POST", "/api/v1/business/relay/push")).status_code == 200
    write_freeze.set_state(frozen=True, max_minutes=15)
    r = await call("POST", "/api/v1/business/relay/push")
    assert r.status_code == 503
    assert r.headers["retry-after"] == "60"
    # No JSON object: the apps read it as «server unreachable» and keep the
    # operation queued (api_client.dart gatewayDownAsOffline).
    assert not r.text.startswith("{")
    # Reads, sign-in and the admin (to lift it) stay open.
    assert (await call("GET", "/api/v1/business/relay/pull")).status_code == 200
    assert (await call("POST", "/api/v1/auth2/login")).status_code == 200
    assert (await call("POST", "/api/v1/admin/maintenance/write-freeze")).status_code == 200
    write_freeze.set_state(frozen=False)
    assert (await call("POST", "/api/v1/business/relay/push")).status_code == 200


def test_freeze_ends_by_itself():
    t0 = 1_000_000.0
    s = write_freeze.set_state(frozen=True, max_minutes=15, now=t0)
    assert s["frozen"] and s["until"] == t0 + 900
    assert write_freeze.refuses("POST", "/api/v1/x", now=t0 + 899)
    assert not write_freeze.refuses("POST", "/api/v1/x", now=t0 + 901)
    # Capped: a forgotten freeze can never outlive an hour.
    s = write_freeze.set_state(frozen=True, max_minutes=10_000, now=t0)
    assert s["until"] == t0 + 3600


def test_retired_server_never_takes_a_write_again():
    t0 = 2_000_000.0
    write_freeze.set_state(frozen=True, retired=True, now=t0)
    far = t0 + 30 * 86400
    assert write_freeze.refuses("PUT", "/api/v1/business/x", now=far)
    # An ordinary unfreeze (e.g. the 15-minute release) does not reopen it.
    s = write_freeze.set_state(frozen=False, now=far)
    assert s["retired"] and s["frozen"]
    assert write_freeze.refuses("DELETE", "/api/v1/business/x", now=far)
    # Only an explicit rollback does.
    s = write_freeze.set_state(frozen=False, retired=False, now=far)
    assert not s["frozen"] and not s["retired"]
    assert not write_freeze.refuses("POST", "/api/v1/business/x", now=far)


# ── 08-12g: switchover hold, restarts, restored servers ─────────────────────
def _restart():
    """A new process: nothing cached, ownership not yet checked."""
    write_freeze._cache = (-1.0, None)
    write_freeze._verified = False


def test_switch_hold_never_ends_by_itself():
    t0 = 3_000_000.0
    s = write_freeze.set_state(frozen=True, hold=True, now=t0)
    assert s["frozen"] and s["hold"] and s["until"] is None and s["reason"] == "switch"
    # Long after any timer, and after a restart.
    _restart()
    assert write_freeze.refuses("POST", "/api/v1/business/relay/push", now=t0 + 7 * 86400)
    # A plain unfreeze (e.g. a 15-minute release) does not lift it.
    write_freeze.set_state(frozen=False, now=t0 + 60)
    assert write_freeze.refuses("POST", "/api/v1/x", now=t0 + 61)
    # Retirement supersedes it; only the explicit cancel opens.
    s = write_freeze.set_state(frozen=False, hold=False, now=t0 + 120)
    assert not s["frozen"] and not write_freeze.refuses("POST", "/api/v1/x", now=t0 + 121)


def test_unreadable_state_file_stays_closed(tmp_path):
    with open(write_freeze._path(), "w") as f:
        f.write("{half a reco")
    _restart()
    s = write_freeze.state()
    assert s["frozen"] and s["hold"] and s["reason"] == "unreadable"
    assert write_freeze.refuses("POST", "/api/v1/business/relay/push")


def test_writes_wait_for_the_ownership_check(monkeypatch):
    monkeypatch.setenv("FYONA_WRITE_FREEZE_OWNER_CHECK", "1")
    _restart()
    assert write_freeze.refuses("POST", "/api/v1/business/relay/push")
    assert not write_freeze.refuses("GET", "/api/v1/business/relay/pull")
    write_freeze._verified = True
    assert not write_freeze.refuses("POST", "/api/v1/business/relay/push")


def _server(tmp_path, monkeypatch, name):
    """Another machine: its own state folder and machine id."""
    d = tmp_path / name
    d.mkdir(exist_ok=True)
    (d / "machine-id").write_text(f"machine-{name}")
    monkeypatch.setenv("FYONA_WRITE_FREEZE_FILE", str(d / "write-freeze.json"))
    monkeypatch.setenv("FYONA_MACHINE_ID_FILE", str(d / "machine-id"))
    _restart()
    return write_freeze.instance_id()


@pytest.mark.asyncio
async def test_restored_server_stays_closed_until_the_old_one_is_proven_retired(tmp_path, monkeypatch):
    import os
    if os.environ.get("FYONA_TEST_CUTOVER_SOCKET") is None:
        pytest.skip("needs the throw-away PostgreSQL (backend_tests.sh)")
    from sqlalchemy import delete
    from app.core.database import Base, async_session_factory, engine
    import app.main  # noqa: F401 - every entity
    from app.domain.entities.payment_entities import AppSetting

    await engine.dispose()  # connections of an earlier test belong to a closed loop
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    async with async_session_factory() as db:
        await db.execute(delete(AppSetting).where(AppSetting.key == write_freeze.OWNER_KEY))
        await db.commit()
    try:
        # Server A starts first: it claims the database and stays open.
        a = _server(tmp_path, monkeypatch, "a")
        async with async_session_factory() as db:
            assert (await write_freeze.verify_ownership(db))["outcome"] == "claimed"
        assert not write_freeze.refuses("POST", "/api/v1/x")
        # Switch: hold on A (no expiry), final backup taken, A retired.
        async with async_session_factory() as db:
            await write_freeze.change(db, frozen=True, hold=True)
        assert write_freeze.state()["hold"]

        # B comes up on the restored database (same rows, other machine).
        b = _server(tmp_path, monkeypatch, "b")
        assert a != b
        async with async_session_factory() as db:
            assert (await write_freeze.verify_ownership(db))["outcome"] == "restored"
        assert write_freeze.refuses("POST", "/api/v1/x", now=10**12)  # no timer opens it
        _restart()  # a restart of B keeps it closed
        async with async_session_factory() as db:
            await write_freeze.verify_ownership(db)
        assert write_freeze.refuses("POST", "/api/v1/x")
        # A plain unfreeze, no proof, a wrong proof: all refused.
        async with async_session_factory() as db:
            await write_freeze.change(db, frozen=False)
            assert write_freeze.refuses("POST", "/api/v1/x")
            for proof in (None, "0" * 24, b):
                with pytest.raises(write_freeze.OpenRefused):
                    await write_freeze.change(db, frozen=False, hold=False, retired_instance=proof)
        assert write_freeze.refuses("POST", "/api/v1/x")
        # The proof: the instance the OLD server reports as retired.
        async with async_session_factory() as db:
            s = await write_freeze.change(db, frozen=False, hold=False, retired_instance=a)
        assert not s["frozen"] and not write_freeze.refuses("POST", "/api/v1/x")
        _restart()  # B now owns the database: a restart keeps it open
        async with async_session_factory() as db:
            assert (await write_freeze.verify_ownership(db))["outcome"] == "owner"
            assert (await write_freeze.describe(db))["owner"] == b
        assert not write_freeze.refuses("POST", "/api/v1/x")
    finally:
        async with async_session_factory() as db:
            await db.execute(delete(AppSetting).where(AppSetting.key == write_freeze.OWNER_KEY))
            await db.commit()
        await engine.dispose()


@pytest.mark.asyncio
async def test_retired_server_stays_retired_even_if_its_state_file_is_lost(tmp_path, monkeypatch):
    import os
    if os.environ.get("FYONA_TEST_CUTOVER_SOCKET") is None:
        pytest.skip("needs the throw-away PostgreSQL (backend_tests.sh)")
    from sqlalchemy import delete
    from app.core.database import Base, async_session_factory, engine
    import app.main  # noqa: F401
    from app.domain.entities.payment_entities import AppSetting

    await engine.dispose()  # connections of an earlier test belong to a closed loop
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    async with async_session_factory() as db:
        await db.execute(delete(AppSetting).where(AppSetting.key == write_freeze.OWNER_KEY))
        await db.commit()
    try:
        _server(tmp_path, monkeypatch, "old")
        async with async_session_factory() as db:
            await write_freeze.verify_ownership(db)
            await write_freeze.change(db, frozen=True, hold=True)
            s = await write_freeze.change(db, frozen=True, retired=True)
        assert s["retired"] and not s["hold"]
        os.remove(write_freeze._path())  # state folder wiped, then a restart
        _restart()
        async with async_session_factory() as db:
            assert (await write_freeze.verify_ownership(db))["outcome"] == "retired"
        assert write_freeze.refuses("POST", "/api/v1/x", now=10**12)
        # Owner rollback reopens it.
        async with async_session_factory() as db:
            s = await write_freeze.change(db, frozen=False, retired=False)
        assert not s["frozen"]
        _restart()
        async with async_session_factory() as db:
            assert (await write_freeze.verify_ownership(db))["outcome"] == "owner"
        assert not write_freeze.refuses("POST", "/api/v1/x")
    finally:
        async with async_session_factory() as db:
            await db.execute(delete(AppSetting).where(AppSetting.key == write_freeze.OWNER_KEY))
            await db.commit()
        await engine.dispose()
