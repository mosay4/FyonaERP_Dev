"""Owner 06-12: password change from its own page.
Primary device: no old password, no code. Secondary device: the old
password, or a code that only the primary device shows."""
from sqlalchemy import select

from app.core.security import verify_password
from app.domain.entities.auth_entities import User

from tests.unit.auth2_support import (  # noqa: F401
    PASSWORD, DeviceKey, auth_headers, drain, env, proof, register,
)
from tests.unit.test_auth2_flows import _login, _verify_new_device

NEW = "N3w-Passw0rd!x"


async def _second_device(env, primary, p_auth):
    second = DeviceKey(name="Second phone")
    r = await _login(env, second, signed=False)
    body = r.json()

    async def from_primary(start):
        h = auth_headers(p_auth, primary)
        r = await env.client.post(f"/auth2/approvals/{start['challenge_id']}/code",
                                  json=await proof(env, primary, "approval_code"), headers=h)
        return r.json()["code"]

    _start, r = await _verify_new_device(env, second, body["verification_id"], "device",
                                         from_primary)
    assert r.status_code == 200, r.text
    return second, r.json()


async def _password_ok(env, password):
    async with env.factory() as db:
        user = (await db.execute(select(User))).scalar_one()
        return verify_password(password, user.password_hash)


async def test_primary_changes_without_old_password_or_code(env):
    primary = DeviceKey(name="Primary")
    auth = await register(env, primary)
    h = auth_headers(auth, primary)
    opts = (await env.client.get("/auth2/password/change/options", headers=h)).json()
    assert opts["is_primary"] is True
    # Without the device's own proof it is refused.
    r = await env.client.post("/auth2/password/change", headers=h,
                              json={"mode": "primary", "new_password": NEW})
    assert r.status_code == 401, r.text
    r = await env.client.post("/auth2/password/change", headers=h, json={
        "mode": "primary", "new_password": NEW,
        **(await proof(env, primary, "password_change"))})
    assert r.status_code == 200, r.text
    assert await _password_ok(env, NEW)


async def test_secondary_needs_old_password_or_primary_code(env):
    primary = DeviceKey(name="Primary")
    p_auth = await register(env, primary)
    second, s_auth = await _second_device(env, primary, p_auth)
    hs = auth_headers(s_auth, second)
    opts = (await env.client.get("/auth2/password/change/options", headers=hs)).json()
    assert opts["is_primary"] is False and opts["can_code"] is True
    assert opts["primary_name"] == "Primary"
    # «primary» mode from a secondary device: refused.
    r = await env.client.post("/auth2/password/change", headers=hs, json={
        "mode": "primary", "new_password": NEW,
        **(await proof(env, second, "password_change"))})
    assert r.status_code == 403, r.text
    # Wrong old password: refused.
    r = await env.client.post("/auth2/password/change", headers=hs, json={
        "mode": "current", "current_password": "wrong-pass-123", "new_password": NEW})
    assert r.status_code == 401, r.text
    # Code from the primary device.
    r = await env.client.post("/auth2/password/change/code", headers=hs)
    assert r.status_code == 200, r.text
    cid = r.json()["challenge_id"]
    await drain(env)
    hp = auth_headers(p_auth, primary)
    pending = (await env.client.get("/auth2/approvals/pending", headers=hp)).json()
    assert [(p["approval_id"], p["kind"]) for p in pending] == [(cid, "password_change")]
    # The secondary device never sees its own request.
    assert (await env.client.get("/auth2/approvals/pending", headers=hs)).json() == []
    r = await env.client.post(f"/auth2/approvals/{cid}/code", headers=hp,
                              json=await proof(env, primary, "approval_code"))
    assert r.status_code == 200, r.text
    code = r.json()["code"]
    sms_before = len(env.sms.sent)
    r = await env.client.post("/auth2/password/change", headers=hs, json={
        "mode": "code", "challenge_id": cid, "code": code, "new_password": NEW,
        **(await proof(env, second, "password_change"))})
    assert r.status_code == 200, r.text
    assert await _password_ok(env, NEW)
    assert len(env.sms.sent) == sms_before  # never a paid message


async def test_old_password_still_works_and_primary_cannot_ask_for_code(env):
    primary = DeviceKey(name="Primary")
    auth = await register(env, primary)
    h = auth_headers(auth, primary)
    r = await env.client.post("/auth2/password/change/code", headers=h)
    assert r.status_code >= 400
    r = await env.client.post("/auth2/password/change", headers=h, json={
        "mode": "current", "current_password": PASSWORD, "new_password": NEW})
    assert r.status_code == 200, r.text
    assert await _password_ok(env, NEW)
