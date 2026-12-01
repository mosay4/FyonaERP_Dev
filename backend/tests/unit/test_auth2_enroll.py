"""The device signed in through the password login has no device key on the
server: the account's own primary device answered «هذا الجهاز غير موثوق» on
the phone change and on the trusted devices page (owner, 01-12)."""

from __future__ import annotations

from sqlalchemy import delete, select

from app.domain.entities.auth2_entities import AuthDevice
from app.domain.entities.auth_entities import UserSession

from tests.unit.auth2_support import DeviceKey, auth_headers, env, proof, register  # noqa: F401
from tests.unit.auth2_support import PHONE2


async def _unbind(env, *, primary: bool = True, keep_devices: bool = False):
    """Turns the registered session into a password-login one: the build id as
    fingerprint and (unless kept) no device rows — the owner's QA account."""
    async with env.factory() as db:
        if not keep_devices:
            await db.execute(delete(AuthDevice))
        s = (await db.execute(select(UserSession))).scalars().all()[-1]
        s.fingerprint = "android:UP1A.231005.007"
        s.is_primary = primary
        await db.commit()


async def _enroll(env, auth, dev):
    return await env.client.post("/auth2/devices/enroll", json={
        "device": dev.payload(), **(await proof(env, dev, "enroll"))},
        headers=auth_headers(auth, dev))


class TestEnroll:
    async def test_primary_session_without_devices_becomes_trusted_primary(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        await _unbind(env)
        h = auth_headers(auth, dev)
        # Before: exactly what the owner saw.
        r = await env.client.get("/auth2/devices", headers=h)
        assert r.status_code == 403 and r.json()["detail"]["code"] == "device_not_trusted"
        r = await _enroll(env, auth, dev)
        assert r.status_code == 200, r.text
        assert r.json() == {"device_id": dev.id, "is_primary": True, "trusted": True}
        rows = (await env.client.get("/auth2/devices", headers=h)).json()
        assert [(d["device_id"], d["is_primary"], d["trusted"], d["current"]) for d in rows] == [
            (dev.id, True, True, True)]
        # The phone change works from it, with its key only.
        r = await env.client.post("/auth2/phone/change/start", json={
            "new_phone_e164": PHONE2, **(await proof(env, dev, "phone_change"))}, headers=h)
        assert r.status_code == 200, r.text
        # Idempotent.
        assert (await _enroll(env, auth, dev)).json()["trusted"] is True

    async def test_needs_the_key_proof(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        await _unbind(env)
        r = await env.client.post("/auth2/devices/enroll", json={
            "device": dev.payload(), "nonce": "x", "signature": "y"},
            headers=auth_headers(auth, dev))
        assert r.status_code == 401
        other = DeviceKey(device_id=dev.id)  # same id, another key: no proof
        r = await env.client.post("/auth2/devices/enroll", json={
            "device": dev.payload(), **(await proof(env, other, "enroll"))},
            headers=auth_headers(auth, dev))
        assert r.status_code == 401

    async def test_a_second_session_is_listed_but_not_trusted(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        await _unbind(env, primary=False)
        r = await _enroll(env, auth, dev)
        assert r.status_code == 200, r.text
        assert r.json()["trusted"] is False

    async def test_never_takes_over_when_a_trusted_device_exists(self, env):
        owner = DeviceKey()
        auth = await register(env, owner)
        # The same account's password session on ANOTHER install (still the
        # primary session): the account already has a trusted primary device.
        await _unbind(env, keep_devices=True)
        intruder = DeviceKey()
        r = await _enroll(env, auth, intruder)
        assert r.status_code == 200, r.text
        assert r.json()["trusted"] is False and r.json()["is_primary"] is False
        async with env.factory() as db:
            prim = (await db.execute(select(AuthDevice).where(
                AuthDevice.is_primary.is_(True)))).scalar_one()
            assert prim.device_id == owner.id and prim.trusted

    async def test_a_session_bound_to_another_key_is_refused(self, env):
        owner = DeviceKey()
        auth = await register(env, owner)
        r = await _enroll(env, auth, DeviceKey())
        assert r.status_code == 403
