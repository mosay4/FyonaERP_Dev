"""Recovery switch (prompt 10, 08-12): temporary write freeze + retired server."""
import pytest
from fastapi import FastAPI
from httpx import ASGITransport, AsyncClient

from app.core import asgi_layers, write_freeze


@pytest.fixture(autouse=True)
def freeze_file(tmp_path, monkeypatch):
    monkeypatch.setenv("FYONA_WRITE_FREEZE_FILE", str(tmp_path / "write-freeze.json"))
    write_freeze._cache = (-1.0, None)
    yield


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
