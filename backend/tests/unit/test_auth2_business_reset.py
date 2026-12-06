"""Owner 06-12: the whole Business account is reset directly from the
primary device; any other device needs a code shown on the primary device
or sent by WhatsApp to the account's number. The grant it gets is what
/branches/reset-all requires."""
from uuid import uuid4

from sqlalchemy import select

from app.domain.entities.auth_entities import User
from app.domain.services import business_reset_events as resets

from tests.unit.auth2_support import (  # noqa: F401
    DeviceKey, auth_headers, drain, env, proof, register,
)
from tests.unit.test_auth2_password_change import _second_device


async def test_primary_resets_with_its_own_key(env):
    primary = DeviceKey(name="Primary")
    auth = await register(env, primary)
    h = auth_headers(auth, primary)
    opts = (await env.client.get("/auth2/business-reset/options", headers=h)).json()
    assert opts["is_primary"] is True and opts["can_device"] is False
    # Without the device's own proof: refused.
    r = await env.client.post("/auth2/business-reset/authorize", headers=h,
                              json={"mode": "primary"})
    assert r.status_code == 401, r.text
    r = await env.client.post("/auth2/business-reset/authorize", headers=h, json={
        "mode": "primary", **(await proof(env, primary, "business_reset"))})
    assert r.status_code == 200, r.text
    async with env.factory() as db:
        user = (await db.execute(select(User))).scalar_one()
    claims = resets.check_grant(r.json()["grant"], user.id)
    assert claims is not None and claims["dev"] == primary.id
    assert resets.check_grant(r.json()["grant"], uuid4()) is None
    # The primary never asks itself for a code.
    r = await env.client.post("/auth2/business-reset/code", headers=h, json={"channel": "device"})
    assert r.status_code >= 400


async def test_secondary_needs_the_primary_code(env):
    primary = DeviceKey(name="Primary")
    p_auth = await register(env, primary)
    second, s_auth = await _second_device(env, primary, p_auth)
    hs = auth_headers(s_auth, second)
    opts = (await env.client.get("/auth2/business-reset/options", headers=hs)).json()
    assert opts["is_primary"] is False and opts["can_device"] is True
    assert opts["primary_name"] == "Primary" and opts["can_whatsapp"] is True
    # «primary» from a secondary device: refused.
    r = await env.client.post("/auth2/business-reset/authorize", headers=hs, json={
        "mode": "primary", **(await proof(env, second, "business_reset"))})
    assert r.status_code == 403, r.text
    r = await env.client.post("/auth2/business-reset/code", headers=hs, json={"channel": "device"})
    assert r.status_code == 200, r.text
    cid = r.json()["challenge_id"]
    await drain(env)
    hp = auth_headers(p_auth, primary)
    pending = (await env.client.get("/auth2/approvals/pending", headers=hp)).json()
    assert [(p["approval_id"], p["kind"]) for p in pending] == [(cid, "business_reset")]
    r = await env.client.post(f"/auth2/approvals/{cid}/code", headers=hp,
                              json=await proof(env, primary, "approval_code"))
    assert r.status_code == 200, r.text
    code = r.json()["code"]
    # A wrong code: refused.
    r = await env.client.post("/auth2/business-reset/authorize", headers=hs, json={
        "mode": "code", "challenge_id": cid, "code": "000000",
        **(await proof(env, second, "business_reset"))})
    assert r.status_code >= 400
    r = await env.client.post("/auth2/business-reset/authorize", headers=hs, json={
        "mode": "code", "challenge_id": cid, "code": code,
        **(await proof(env, second, "business_reset"))})
    assert r.status_code == 200, r.text
    assert r.json()["grant"]


async def test_secondary_can_ask_for_whatsapp(env):
    primary = DeviceKey(name="Primary")
    p_auth = await register(env, primary)
    second, s_auth = await _second_device(env, primary, p_auth)
    hs = auth_headers(s_auth, second)
    r = await env.client.post("/auth2/business-reset/code", headers=hs,
                              json={"channel": "whatsapp"})
    assert r.status_code == 200, r.text
    assert r.json()["channel"] in ("whatsapp", "sms")
    # Not shown on the primary device: it went to the phone.
    hp = auth_headers(p_auth, primary)
    pending = (await env.client.get("/auth2/approvals/pending", headers=hp)).json()
    assert pending == []

