"""Auth v2 end-to-end flows against the real routes (mocked providers)."""

import base64
import hashlib
import json
import time

import httpx
import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from sqlalchemy import select

from app.core import outbound_http
from app.core.security import hash_password, verify_password
from app.domain.entities.auth2_entities import AuthDevice, AuthIdentity, OtpChallenge
from app.domain.entities.auth_entities import User, UserSession
from app.domain.entities.notification_entities import AppNotification
from app.domain.services import device_proof, social_auth
from app.domain.services.otp import engine

from tests.unit.auth2_support import (  # noqa: F401
    PASSWORD,
    PHONE,
    PHONE2,
    DeviceKey,
    auth_headers,
    drain,
    env,
    nonce,
    proof,
    register,
)


async def _login(env, dev, phone=PHONE, password=PASSWORD, signed=True):
    body = {"phone_e164": phone, "password": password, "device": dev.payload()}
    if signed:
        body.update(await proof(env, dev, "login"))
    return await env.client.post("/auth2/login", json=body)


async def _verify_new_device(env, dev, verification_id, channel, code_source):
    r = await env.client.post("/auth2/login/verify/start",
                              json={"verification_id": verification_id, "channel": channel})
    assert r.status_code == 200, r.text
    start = r.json()
    await drain(env)
    code = await code_source(start)
    r = await env.client.post("/auth2/login/verify", json={
        "challenge_id": start["challenge_id"], "code": code,
        **(await proof(env, dev, "login_verify"))})
    return start, r


class TestDeviceProof:
    async def test_signature_roundtrip_and_nonce_single_use(self, env):
        dev = DeviceKey()
        n = await nonce(env, dev)
        sig = dev.sign(n, "login")
        assert device_proof.verify_signature(dev.public_b64, n, dev.id, "login", sig)
        assert not device_proof.verify_signature(dev.public_b64, n, dev.id, "refresh", sig)
        assert not device_proof.verify_signature(DeviceKey().public_b64, n, dev.id, "login", sig)
        async with env.factory() as db:
            assert await device_proof.check_proof(db, public_key_b64=dev.public_b64,
                                                  device_id=dev.id, purpose="login",
                                                  nonce=n, signature=sig)
            assert not await device_proof.check_proof(db, public_key_b64=dev.public_b64,
                                                      device_id=dev.id, purpose="login",
                                                      nonce=n, signature=sig)
            await db.commit()

    def test_rejects_non_p256_keys(self):
        from cryptography.hazmat.primitives import serialization

        k = ec.generate_private_key(ec.SECP384R1()).public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
        with pytest.raises(device_proof.InvalidPublicKey):
            device_proof.load_public_key(base64.b64encode(k).decode())


class TestRegisterAndLogin:
    async def test_register_creates_primary_trusted_device(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        assert auth["access_token"] and auth["refresh_token"] and auth["session_id"]
        assert auth["device"] == {"device_id": dev.id, "is_primary": True, "trusted": True}
        assert auth["user"]["phone"] == PHONE and auth["user"]["phone_verified"] is True
        assert auth["user"]["email"] == ""
        async with env.factory() as db:
            user = (await db.execute(select(User).where(User.phone_e164 == PHONE))).scalar_one()
            assert user.password_hash.startswith("$argon2id$")
            session = (await db.execute(select(UserSession))).scalar_one()
            assert session.fingerprint == dev.id and session.is_primary
        r = await env.client.get("/auth/me", headers=auth_headers(auth, dev))
        assert r.status_code == 200

    async def test_register_rejects_taken_phone_and_bad_input(self, env):
        await register(env, DeviceKey())
        r = await env.client.post("/auth2/register/start", json={
            "full_name": "Other", "phone_e164": PHONE, "password": PASSWORD,
            "device": DeviceKey().payload()})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "phone_taken"
        r = await env.client.post("/auth2/register/start", json={
            "full_name": "Other", "phone_e164": "+1555", "password": PASSWORD,
            "device": DeviceKey().payload()})
        assert r.json()["detail"]["code"] == "invalid_phone"
        r = await env.client.post("/auth2/register/start", json={
            "full_name": "Other", "phone_e164": PHONE2, "password": "short",
            "device": DeviceKey().payload()})
        assert r.json()["detail"]["code"] == "weak_password"

    async def test_register_verify_requires_device_proof(self, env):
        dev = DeviceKey()
        r = await env.client.post("/auth2/register/start", json={
            "full_name": "QA", "phone_e164": PHONE, "password": PASSWORD,
            "device": dev.payload()})
        start = r.json()
        await drain(env)
        other = DeviceKey(device_id=dev.id)
        n = await nonce(env, dev)
        r = await env.client.post("/auth2/register/verify", json={
            "challenge_id": start["challenge_id"], "code": env.wa.last_code,
            "nonce": n, "signature": other.sign(n, "register_verify")})
        assert r.status_code == 401 and r.json()["detail"]["code"] == "invalid_device_proof"
        r = await env.client.post("/auth2/register/verify", json={
            "challenge_id": start["challenge_id"], "code": env.wa.last_code,
            **(await proof(env, dev, "register_verify"))})
        assert r.status_code == 200

    async def test_trusted_device_logs_in_without_otp(self, env):
        dev = DeviceKey()
        await register(env, dev)
        sent = len(env.wa.sent)
        r = await _login(env, dev)
        assert r.status_code == 200, r.text
        assert r.json()["device"]["is_primary"] is True and len(env.wa.sent) == sent
        r = await _login(env, dev, password="Wrong-password-1")
        assert r.status_code == 401 and r.json()["detail"]["code"] == "invalid_credentials"
        r = await _login(env, dev, phone=PHONE2)
        assert r.status_code == 401

    async def test_new_device_primary_approval_flow(self, env):
        primary = DeviceKey(name="Primary phone")
        p_auth = await register(env, primary)
        async with env.factory() as db:
            from app.domain.entities.push_entities import DeviceToken

            user = (await db.execute(select(User))).scalar_one()
            db.add(DeviceToken(user_id=user.id, token="fcm-primary", platform="android"))
            await db.commit()
        new = DeviceKey(name="New tablet")
        r = await _login(env, new, signed=False)
        assert r.status_code == 202, r.text
        body = r.json()
        assert body["needs_verification"] and body["options"] == ["device", "whatsapp"]
        assert body["primary_device"]["name"] == "Primary phone"
        sms_before = len(env.sms.sent)

        async def from_primary(start):
            h = auth_headers(p_auth, primary)
            pending = (await env.client.get("/auth2/approvals/pending", headers=h)).json()
            assert [p["approval_id"] for p in pending] == [start["challenge_id"]]
            assert pending[0]["device"]["name"] == "New tablet"
            r = await env.client.post(f"/auth2/approvals/{start['challenge_id']}/code",
                                      json=await proof(env, primary, "approval_code"),
                                      headers=h)
            assert r.status_code == 200, r.text
            return r.json()["code"]

        start, r = await _verify_new_device(env, new, body["verification_id"], "device",
                                            from_primary)
        assert start["channel"] == "device"
        assert r.status_code == 200, r.text
        assert r.json()["device"] == {"device_id": new.id, "is_primary": False, "trusted": True}
        # FCM data push without the code + in-app notification row.
        assert env.pushes and env.pushes[0][1] == {"type": "login_approval",
                                                   "approval_id": start["challenge_id"]}
        assert all(len(str(v)) != 6 or not str(v).isdigit() for v in env.pushes[0][1].values())
        async with env.factory() as db:
            notif = (await db.execute(select(AppNotification))).scalars().all()
            assert notif and notif[0].route == f"/security/approvals?id={start['challenge_id']}"
        assert len(env.sms.sent) == sms_before
        # Now trusted: signs in without verification.
        assert (await _login(env, new)).status_code == 200

    async def test_trusted_device_still_approves_after_phone_cycle_started(self, env):
        """Owner 05-12 (flow C): 60 s without approval starts WhatsApp → SMS;
        the trusted device can still approve, and that stops the cycle."""
        primary = DeviceKey(name="Primary phone")
        p_auth = await register(env, primary)
        new = DeviceKey(name="New tablet")
        r = await _login(env, new, signed=False)
        vid = r.json()["verification_id"]
        r = await env.client.post("/auth2/login/verify/start",
                                  json={"verification_id": vid, "channel": "device"})
        assert r.status_code == 200, r.text
        cid = r.json()["challenge_id"]
        await drain(env)
        env.clock.advance(61)
        await drain(env)
        wa_after_switch = len(env.wa.sent)
        assert wa_after_switch >= 1  # the phone cycle started
        h = auth_headers(p_auth, primary)
        pending = (await env.client.get("/auth2/approvals/pending", headers=h)).json()
        assert [p["approval_id"] for p in pending] == [cid]
        r = await env.client.post(f"/auth2/approvals/{cid}/code",
                                  json=await proof(env, primary, "approval_code"), headers=h)
        assert r.status_code == 200, r.text
        code = r.json()["code"]
        env.clock.advance(120)
        await drain(env)
        assert len(env.wa.sent) == wa_after_switch and env.sms.sent == []  # stopped
        r = await env.client.post("/auth2/login/verify", json={
            "challenge_id": cid, "code": code, **(await proof(env, new, "login_verify"))})
        assert r.status_code == 200, r.text

    async def test_new_device_whatsapp_option_and_no_sms(self, env):
        await register(env, DeviceKey())
        new = DeviceKey()
        r = await _login(env, new, signed=False)
        vid = r.json()["verification_id"]
        r = await env.client.post("/auth2/login/verify/start",
                                  json={"verification_id": vid, "channel": "sms"})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "sms_not_allowed"

        async def from_wa(start):
            return env.wa.last_code

        _start, r = await _verify_new_device(env, new, vid, "whatsapp", from_wa)
        assert r.status_code == 200, r.text
        assert env.sms.sent == []

    async def test_approval_code_needs_trusted_caller_and_deny(self, env):
        primary = DeviceKey()
        p_auth = await register(env, primary)
        new = DeviceKey()
        vid = (await _login(env, new, signed=False)).json()["verification_id"]
        start = (await env.client.post("/auth2/login/verify/start", json={
            "verification_id": vid, "channel": "device"})).json()
        await drain(env)
        h = auth_headers(p_auth, primary)
        n = await nonce(env, primary)
        r = await env.client.post(f"/auth2/approvals/{start['challenge_id']}/code",
                                  json={"nonce": n, "signature": new.sign(n, "approval_code")},
                                  headers=h)
        assert r.status_code == 401
        r = await env.client.post(f"/auth2/approvals/{start['challenge_id']}/code",
                                  json=await proof(env, primary, "approval_code"),
                                  headers={**h, "X-Device-Id": new.id})
        assert r.status_code == 403
        r = await env.client.post(f"/auth2/approvals/{start['challenge_id']}/deny", headers=h)
        assert r.status_code == 200
        r = await env.client.post("/auth2/otp/status", json={"challenge_id": start["challenge_id"]})
        assert r.json()["status"] == "failed"

    async def test_device_limit_is_kept(self, env, monkeypatch):
        monkeypatch.setattr(env.settings, "MAX_ACTIVE_SESSIONS", 1)
        await register(env, DeviceKey())
        r = await _login(env, DeviceKey(), signed=False)
        assert r.status_code == 409 and r.json()["detail"]["code"] == "device_limit"

    async def test_legacy_bcrypt_hash_is_rehashed(self, env):
        dev = DeviceKey()
        await register(env, dev)
        import bcrypt

        async with env.factory() as db:
            user = (await db.execute(select(User))).scalar_one()
            user.password_hash = bcrypt.hashpw(PASSWORD.encode(), bcrypt.gensalt()).decode()
            await db.commit()
        assert (await _login(env, dev)).status_code == 200
        async with env.factory() as db:
            user = (await db.execute(select(User))).scalar_one()
            assert user.password_hash.startswith("$argon2id$")
            assert verify_password(PASSWORD, user.password_hash)


class TestDevicesAndRefresh:
    async def _two_devices(self, env):
        primary = DeviceKey()
        p_auth = await register(env, primary)
        second = DeviceKey()
        vid = (await _login(env, second, signed=False)).json()["verification_id"]

        async def from_wa(start):
            return env.wa.last_code

        _s, r = await _verify_new_device(env, second, vid, "whatsapp", from_wa)
        assert r.status_code == 200, r.text
        return primary, p_auth, second, r.json()

    async def test_refresh_is_device_bound_and_revocation_kills_it(self, env):
        primary, p_auth, second, s_auth = await self._two_devices(env)
        r = await env.client.post("/auth2/refresh", json={
            "refresh_token": s_auth["refresh_token"], "device_id": second.id,
            **(await proof(env, second, "refresh"))})
        assert r.status_code == 200, r.text
        s_auth = {**s_auth, **r.json()}
        r = await env.client.post("/auth2/refresh", json={
            "refresh_token": s_auth["refresh_token"], "device_id": primary.id,
            **(await proof(env, primary, "refresh"))})
        assert r.status_code == 401
        devices = (await env.client.get("/auth2/devices",
                                        headers=auth_headers(p_auth, primary))).json()
        assert [d["is_primary"] for d in devices] == [True, False]
        assert devices[0]["current"] is True
        # Second device cannot revoke the primary; primary revokes second.
        r = await env.client.post(f"/auth2/devices/{primary.id}/revoke",
                                  headers=auth_headers(s_auth, second))
        assert r.status_code == 409
        r = await env.client.post(f"/auth2/devices/{second.id}/revoke",
                                  headers=auth_headers(p_auth, primary))
        assert r.status_code == 200
        r = await env.client.post("/auth2/refresh", json={
            "refresh_token": s_auth["refresh_token"], "device_id": second.id,
            **(await proof(env, second, "refresh"))})
        assert r.status_code == 401
        assert r.json()["detail"]["code"] in ("device_revoked", "verification_expired")
        r = await env.client.get("/auth/me", headers=auth_headers(s_auth, second))
        assert r.status_code == 401
        # Next login from the revoked device requires verification again.
        assert (await _login(env, second)).status_code == 202

    async def test_rename_and_make_primary(self, env):
        primary, p_auth, second, s_auth = await self._two_devices(env)
        r = await env.client.post(f"/auth2/devices/{second.id}/rename", json={"name": "مكتب"},
                                  headers=auth_headers(p_auth, primary))
        assert r.status_code == 200 and r.json()["name"] == "مكتب"
        r = await env.client.post(f"/auth2/devices/{primary.id}/make-primary",
                                  json=await proof(env, second, "make_primary"),
                                  headers=auth_headers(s_auth, second))
        assert r.status_code == 403
        r = await env.client.post(f"/auth2/devices/{second.id}/make-primary",
                                  json=await proof(env, primary, "make_primary"),
                                  headers=auth_headers(p_auth, primary))
        assert r.status_code == 200, r.text
        async with env.factory() as db:
            devs = {d.device_id: d.is_primary for d in
                    (await db.execute(select(AuthDevice))).scalars().all()}
            assert devs == {primary.id: False, second.id: True}
            sess = {s.fingerprint: s.is_primary for s in
                    (await db.execute(select(UserSession).where(
                        UserSession.is_active.is_(True)))).scalars().all()}
            assert sess[second.id] is True and sess[primary.id] is False

    async def test_claim_primary_waits_and_can_be_cancelled(self, env):
        from datetime import timedelta

        from app.domain.entities.auth2_entities import PrimaryTransfer
        from app.domain.services.auth2_service import apply_due_primary_transfers

        primary, p_auth, second, s_auth = await self._two_devices(env)
        r = await env.client.post("/auth2/devices/claim-primary",
                                  headers=auth_headers(s_auth, second))
        assert r.status_code == 200 and r.json()["pending"]["status"] == "pending"
        assert r.json()["applies_at"]
        rows = (await env.client.get("/auth2/devices", headers=auth_headers(p_auth, primary))).json()
        claim = {d["device_id"]: d["primary_claim_until"] for d in rows}
        assert claim[second.id] == r.json()["applies_at"] and claim[primary.id] is None
        r = await env.client.post("/auth2/devices/claim-primary/cancel",
                                  headers=auth_headers(p_auth, primary))
        assert r.status_code == 200
        r = await env.client.post("/auth2/devices/claim-primary",
                                  headers=auth_headers(s_auth, second))
        async with env.factory() as db:
            assert await apply_due_primary_transfers(db) == 0
            t = (await db.execute(select(PrimaryTransfer).where(
                PrimaryTransfer.status == "pending"))).scalar_one()
            t.apply_at = t.apply_at - timedelta(hours=49)
            await db.commit()
        async with env.factory() as db:
            assert await apply_due_primary_transfers(db) == 1
        async with env.factory() as db:
            prim = (await db.execute(select(AuthDevice).where(
                AuthDevice.is_primary.is_(True)))).scalar_one()
            assert prim.device_id == second.id


class TestPhoneChangeAndReset:
    async def test_phone_change(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        h = auth_headers(auth, dev)
        r = await env.client.post("/auth2/phone/change/start", json={
            "new_phone_e164": PHONE2}, headers=h)
        assert r.status_code == 401 and r.json()["detail"]["code"] == "reauth_required"
        # A password alone is not a device proof (owner, 01-12).
        r = await env.client.post("/auth2/phone/change/start", json={
            "new_phone_e164": PHONE2, "password": "whatever-it-is"}, headers=h)
        assert r.status_code == 401 and r.json()["detail"]["code"] == "reauth_required"
        r = await env.client.post("/auth2/phone/change/start", json={
            "new_phone_e164": PHONE2, **(await proof(env, dev, "phone_change"))}, headers=h)
        assert r.status_code == 200, r.text
        start = r.json()
        await drain(env)
        assert env.wa.sent[-1]["to"] == PHONE2
        r = await env.client.post("/auth2/phone/change/verify", json={
            "challenge_id": start["challenge_id"], "code": env.wa.last_code}, headers=h)
        assert r.status_code == 200, r.text
        assert r.json()["user"]["phone"] == PHONE2
        assert (await _login(env, dev, phone=PHONE2)).status_code == 200
        assert (await _login(env, dev, phone=PHONE)).status_code == 401

    async def test_phone_change_to_taken_number(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        await register(env, DeviceKey(), phone=PHONE2)
        r = await env.client.post("/auth2/phone/change/start", json={
            "new_phone_e164": PHONE2, **(await proof(env, dev, "phone_change"))},
            headers=auth_headers(auth, dev))
        assert r.status_code == 409 and r.json()["detail"]["code"] == "phone_taken"

    async def test_password_reset_with_sms_fallback(self, env):
        dev = DeviceKey()
        await register(env, dev)
        r = await env.client.post("/auth2/password/forgot", json={"phone_e164": PHONE2})
        assert r.status_code == 404
        # The Android app sends its SMS Retriever hash: the SMS carries it so
        # the app fills the code by itself (owner, 01-12).
        r = await env.client.post("/auth2/password/forgot", json={"phone_e164": PHONE,
                                                                  "device": dev.payload()},
                                  headers={"X-Sms-App-Hash": "AbCdEfGhIj+"})
        assert r.status_code == 200, r.text
        start = r.json()
        await drain(env)
        for _ in range(2):  # WhatsApp, then the WhatsApp retry, without receipt
            env.clock.advance(env.settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS + 1)
            await drain(env)
        status = (await env.client.post("/auth2/otp/status",
                                        json={"challenge_id": start["challenge_id"]})).json()
        assert status["status"] == "fallback_sms" and status["channel"] == "sms"
        assert env.sms.sent[-1]["app_hash"] == "AbCdEfGhIj+"
        r = await env.client.post("/auth2/password/reset", json={
            "challenge_id": start["challenge_id"], "code": env.sms.last_code,
            "new_password": "N3w-Password!"})
        assert r.status_code == 200, r.text
        assert (await _login(env, dev)).status_code == 401
        assert (await _login(env, dev, password="N3w-Password!")).status_code == 200


    async def test_reset_on_a_new_device_signs_that_device_in(self, env):
        """Owner, 04-12: «forgot password» on a second phone, code received,
        new password set → that phone is in the account at once (the code
        to the account's phone was the check). The other devices are out."""
        primary = DeviceKey()
        auth = await register(env, primary)
        phone2 = DeviceKey()
        r = await env.client.post("/auth2/password/forgot", json={
            "phone_e164": PHONE, "device": phone2.payload()})
        assert r.status_code == 200, r.text
        start = r.json()
        await drain(env)
        code = env.wa.last_code
        # A proof from ANOTHER key is refused and does not spend the code.
        stranger = DeviceKey()
        bad = await proof(env, stranger, "password_reset")
        r = await env.client.post("/auth2/password/reset", json={
            "challenge_id": start["challenge_id"], "code": code,
            "new_password": "N3w-Password!", **bad})
        assert r.status_code == 401 and r.json()["detail"]["code"] == "invalid_device_proof"
        r = await env.client.post("/auth2/password/reset", json={
            "challenge_id": start["challenge_id"], "code": code,
            "new_password": "N3w-Password!", **(await proof(env, phone2, "password_reset"))})
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["signed_in"] is True and body["access_token"]
        assert body["device"]["trusted"] is True
        # The new session works right away (same-second «iat» included).
        me = await env.client.get("/auth/me", headers=auth_headers(body, phone2))
        assert me.status_code == 200, me.text
        # The primary device's old session is gone; its new password works
        # there without a code (it is still a trusted device).
        old = await env.client.get("/auth/me", headers=auth_headers(auth, primary))
        assert old.status_code == 401
        assert (await _login(env, primary, password="N3w-Password!")).status_code == 200
        # And the second phone now signs in with the password alone.
        assert (await _login(env, phone2, password="N3w-Password!")).status_code == 200

    async def test_reset_without_device_proof_still_only_changes_the_password(self, env):
        dev = DeviceKey()
        await register(env, dev)
        r = await env.client.post("/auth2/password/forgot", json={"phone_e164": PHONE})
        start = r.json()
        await drain(env)
        r = await env.client.post("/auth2/password/reset", json={
            "challenge_id": start["challenge_id"], "code": env.wa.last_code,
            "new_password": "N3w-Password!"})
        assert r.status_code == 200, r.text
        assert "access_token" not in r.json() and r.json()["ok"] is True


# ── Social (mocked JWKS) ──
class _Issuer:
    def __init__(self):
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self.kid = "kid-1"

    def jwks(self):
        nums = self.key.public_key().public_numbers()

        def b64(i):
            raw = i.to_bytes((i.bit_length() + 7) // 8, "big")
            return base64.urlsafe_b64encode(raw).decode().rstrip("=")

        return {"keys": [{"kty": "RSA", "kid": self.kid, "alg": "RS256", "use": "sig",
                          "n": b64(nums.n), "e": b64(nums.e)}]}

    def token(self, claims):
        enc = lambda d: base64.urlsafe_b64encode(  # noqa: E731
            json.dumps(d).encode()).decode().rstrip("=")
        head = enc({"alg": "RS256", "kid": self.kid, "typ": "JWT"})
        body = enc(claims)
        sig = self.key.sign(f"{head}.{body}".encode(), padding.PKCS1v15(), hashes.SHA256())
        return f"{head}.{body}." + base64.urlsafe_b64encode(sig).decode().rstrip("=")


@pytest.fixture()
def issuer():
    iss = _Issuer()
    social_auth._jwks.clear()

    def handler(request: httpx.Request):
        if request.url.path in ("/oauth2/v3/certs", "/auth/keys"):
            return httpx.Response(200, json=iss.jwks(),
                                  headers={"cache-control": "public, max-age=3600"})
        return httpx.Response(404)

    outbound_http.set_transport_for_tests(httpx.MockTransport(handler))
    yield iss
    outbound_http.set_transport_for_tests(None)
    social_auth._jwks.clear()


def _google_claims(sub="g-123", **kw):
    now = int(time.time())
    return {"iss": "https://accounts.google.com", "aud": social_auth.settings.GOOGLE_WEB_CLIENT_ID,
            "sub": sub, "email": "qa@example.com", "email_verified": True, "name": "QA Google",
            "iat": now, "exp": now + 600, **kw}


class TestSocial:
    async def test_google_new_identity_then_phone_then_trusted(self, env, issuer):
        dev = DeviceKey()
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims()),
            "device": dev.payload()})
        assert r.status_code == 200, r.text
        assert r.json()["needs_phone"] is True
        session = r.json()["social_session"]
        r = await env.client.post("/auth2/social/phone/start", json={
            "social_session": session, "phone_e164": PHONE, "idempotency_key": "s-1"})
        assert r.status_code == 200, r.text
        start = r.json()
        await drain(env)
        r = await env.client.post("/auth2/social/phone/verify", json={
            "challenge_id": start["challenge_id"], "code": env.wa.last_code,
            **(await proof(env, dev, "social_phone_verify"))})
        assert r.status_code == 200, r.text
        assert r.json()["device"]["is_primary"] is True
        assert r.json()["user"]["email"] == "qa@example.com"
        async with env.factory() as db:
            ident = (await db.execute(select(AuthIdentity))).scalar_one()
            assert (ident.provider, ident.subject) == ("google", "g-123")
        n = await nonce(env, dev)
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims()),
            "device": dev.payload(), "nonce": n, "signature": dev.sign(n, "social")})
        assert r.status_code == 200 and r.json()["access_token"]
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims()),
            "device": DeviceKey().payload()})
        assert r.status_code == 202 and r.json()["needs_verification"]

    async def test_google_first_time_completes_without_a_code(self, env, issuer):
        """Owner, 04-12: no message at signup; verified after payment."""
        dev = DeviceKey()
        n = await nonce(env, dev)
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims(sub="g-9")),
            "device": dev.payload(), "nonce": n, "signature": dev.sign(n, "social")})
        session = r.json()["social_session"]
        r = await env.client.post("/auth2/social/phone/complete", json={
            "social_session": session, "phone_e164": PHONE,
            **(await proof(env, DeviceKey(), "social_phone_verify"))})
        assert r.status_code == 401  # another device's key
        r = await env.client.post("/auth2/social/phone/complete", json={
            "social_session": session, "phone_e164": PHONE,
            **(await proof(env, dev, "social_phone_verify"))})
        assert r.status_code == 200, r.text
        assert r.json()["access_token"] and r.json()["phone_verified"] is False
        await drain(env)
        assert env.wa.sent == [] and env.sms.sent == []
        async with env.factory() as db:
            ident = (await db.execute(select(AuthIdentity))).scalar_one()
            assert (ident.provider, ident.subject) == ("google", "g-9")
        # Not paid yet: Google on a new device signs in, no code either.
        other = DeviceKey()
        n = await nonce(env, other)
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims(sub="g-9")),
            "device": other.payload(), "nonce": n, "signature": other.sign(n, "social")})
        assert r.status_code == 200 and r.json()["access_token"]
        assert env.wa.sent == []

    async def test_social_phone_taken(self, env, issuer):
        await register(env, DeviceKey())
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(_google_claims(sub="g-2")),
            "device": DeviceKey().payload()})
        r = await env.client.post("/auth2/social/phone/start", json={
            "social_session": r.json()["social_session"], "phone_e164": PHONE})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "phone_taken"

    async def test_google_rejects_wrong_audience_issuer_and_expiry(self, env, issuer):
        for claims in (_google_claims(aud="other.apps.googleusercontent.com"),
                       _google_claims(iss="https://evil.example"),
                       _google_claims(exp=int(time.time()) - 3600)):
            r = await env.client.post("/auth2/social", json={
                "provider": "google", "id_token": issuer.token(claims),
                "device": DeviceKey().payload()})
            assert r.status_code == 401, r.text
        forged = _Issuer().token(_google_claims())
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": forged, "device": DeviceKey().payload()})
        assert r.status_code == 401

    async def test_apple_nonce_and_private_relay(self, env, issuer, monkeypatch):
        dev = DeviceKey()
        n = await nonce(env, dev)
        now = int(time.time())
        claims = {"iss": "https://appleid.apple.com", "aud": social_auth.settings.APPLE_BUNDLE_ID,
                  "sub": "apple-001", "email": "x1@privaterelay.appleid.com",
                  "email_verified": "true", "is_private_email": "true",
                  "nonce": hashlib.sha256(n.encode()).hexdigest(), "iat": now, "exp": now + 600}
        r = await env.client.post("/auth2/social", json={
            "provider": "apple", "id_token": issuer.token(claims), "nonce": n,
            "full_name": "Apple Person", "device": dev.payload()})
        assert r.status_code == 200, r.text
        assert r.json()["needs_phone"] and r.json()["name_required"] is False
        # Replayed nonce is refused.
        r = await env.client.post("/auth2/social", json={
            "provider": "apple", "id_token": issuer.token(claims), "nonce": n,
            "device": dev.payload()})
        assert r.status_code == 401
        n2 = await nonce(env, dev)
        r = await env.client.post("/auth2/social", json={
            "provider": "apple", "id_token": issuer.token({**claims, "nonce": "zzz"}),
            "nonce": n2, "device": dev.payload()})
        assert r.status_code == 401
        # Client variant: separate raw_nonce for Apple + device nonce/proof.
        n3 = await nonce(env, dev)
        raw = "client-raw-nonce-123"
        r = await env.client.post("/auth2/social", json={
            "provider": "apple", "raw_nonce": raw, "nonce": n3,
            "signature": dev.sign(n3, "social"),
            "id_token": issuer.token({**claims, "nonce": hashlib.sha256(raw.encode()).hexdigest()}),
            "device": dev.payload()})
        assert r.status_code == 200, r.text


class TestAppleClientSecret:
    def test_es256_client_secret(self, tmp_path, monkeypatch):
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

        key = ec.generate_private_key(ec.SECP256R1())
        p8 = tmp_path / "AuthKey.p8"
        p8.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                                         serialization.PrivateFormat.PKCS8,
                                         serialization.NoEncryption()))
        monkeypatch.setattr(social_auth.settings, "APPLE_TEAM_ID", "TEAMID1234")
        monkeypatch.setattr(social_auth.settings, "APPLE_KEY_ID", "KEYID12345")
        monkeypatch.setattr(social_auth.settings, "APPLE_PRIVATE_KEY_PATH", str(p8))
        monkeypatch.setattr(social_auth, "_client_secret", None)
        token = social_auth.apple_client_secret()
        h, p, s = token.split(".")
        pad = lambda x: x + "=" * (-len(x) % 4)  # noqa: E731
        header = json.loads(base64.urlsafe_b64decode(pad(h)))
        claims = json.loads(base64.urlsafe_b64decode(pad(p)))
        assert header == {"alg": "ES256", "kid": "KEYID12345", "typ": "JWT"}
        assert claims["iss"] == "TEAMID1234" and claims["sub"] == social_auth.settings.APPLE_BUNDLE_ID
        assert claims["aud"] == "https://appleid.apple.com"
        assert claims["exp"] - claims["iat"] <= 15777000
        raw = base64.urlsafe_b64decode(pad(s))
        der = encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big"))
        key.public_key().verify(der, f"{h}.{p}".encode(), ec.ECDSA(hashes.SHA256()))
        assert social_auth.apple_client_secret() == token  # cached in memory
        later = social_auth.apple_client_secret(now=claims["exp"] - 86400)
        assert later != token  # renewed before expiry

    async def test_account_delete_revokes_apple(self, env, monkeypatch):
        dev = DeviceKey()
        auth = await register(env, dev)
        revoked = []

        async def fake_revoke(rt):
            revoked.append(rt)
            return True

        monkeypatch.setattr(social_auth, "apple_revoke", fake_revoke)
        from app.domain.services.otp.secrets_box import encrypt

        async with env.factory() as db:
            user = (await db.execute(select(User))).scalar_one()
            db.add(AuthIdentity(user_id=user.id, provider="apple", subject="a-1",
                                refresh_token_enc=encrypt("apple-refresh")))
            await db.commit()
        r = await env.client.post("/auth2/account/delete", json={
            "password": PASSWORD, **(await proof(env, dev, "account_delete"))},
            headers=auth_headers(auth, dev))
        assert r.status_code == 200, r.text
        assert revoked == ["apple-refresh"]
        assert (await _login(env, dev)).status_code == 401


class TestLegacyAndAdmin:
    async def test_email_routes_are_gone(self, env):
        r = await env.client.post("/auth/login", json={"email": "a@b.co", "password": "x" * 8})
        assert r.status_code == 410 and r.json()["detail"]["code"] == "gone"
        r = await env.client.post("/auth/register", json={
            "full_name": "x", "email": "a@b.co", "password": "x" * 8})
        assert r.status_code == 410

    async def test_legacy_login_flag_for_qa(self, env, monkeypatch):
        monkeypatch.setattr(env.settings, "AUTH_LEGACY_EMAIL_ROUTES", "login")
        # Security round 06-12: only the synthetic QA domain may use it; a
        # real account would skip /auth2's new-device approval.
        r = await env.client.post("/auth/login", json={"email": "a@b.co", "password": "x" * 8})
        assert r.status_code == 410
        r = await env.client.post("/auth/login", json={"email": "a@example.test", "password": "x" * 8})
        assert r.status_code == 401
        r = await env.client.post("/auth/register", json={
            "full_name": "xx", "email": "a@b.co", "password": "x" * 8})
        assert r.status_code == 410

    async def test_admin_metrics_and_budgets(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        h = auth_headers(auth, dev)
        assert (await env.client.get("/auth2/admin/otp-metrics", headers=h)).status_code == 403
        async with env.factory() as db:
            user = (await db.execute(select(User))).scalar_one()
            user.is_platform_admin = True
            await db.commit()
        r = await env.client.get("/auth2/admin/otp-metrics", headers=h)
        assert r.status_code == 200, r.text
        data = r.json()
        assert data["challenges"]["by_status"]["verified"] == 1
        assert data["spend"]["sms"]["daily_usd"] == pytest.approx(
            env.settings.AUTH_OTP_BUDGET_SMS_DAILY_USD)
        assert data["limits"]["requests"]["phone"]["hourly"] >= 1
        assert "tawked_verify" in data["provider_spend"]
        r = await env.client.put("/auth2/admin/otp-budgets", json={
            "sms": {"daily_usd": 0.5}, "global": {"monthly_usd": 20},
            "providers": {"tawked_verify": {"daily_usd": 0.75}}}, headers=h)
        assert r.status_code == 200, r.text
        assert r.json()["budgets"]["sms"]["daily_usd"] == 0.5
        assert r.json()["budgets"]["global"]["monthly_usd"] == 20
        assert r.json()["providers"]["tawked_verify"]["daily_usd"] == 0.75
        r = await env.client.put("/auth2/admin/otp-budgets", json={
            "providers": {"nope": {"daily_usd": 1}}}, headers=h)
        assert r.status_code == 422


class TestSessionNeverEndsByItself:
    """A user stays signed in until they sign out or the owner ends the
    session: the hourly refresh must never log them out by itself."""

    async def test_password_login_session_is_renewed_not_ended(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        # Simulate a session from the password login: its fingerprint is the
        # build id, not an auth2 device key.
        async with env.factory() as db:
            s = (await db.execute(select(UserSession))).scalars().first()
            s.fingerprint = "android:UP1A.231005.007"
            await db.commit()
            sid = s.id
        rt = auth["refresh_token"]
        for _ in range(3):  # every hour, again and again
            r = await env.client.post("/auth2/refresh", json={
                "refresh_token": rt, "device_id": dev.id, **(await proof(env, dev, "refresh"))})
            assert r.status_code == 200, r.text
            rt = r.json()["refresh_token"]
        # The owner ends the session: now (and only now) it is over.
        async with env.factory() as db:
            s = await db.get(UserSession, sid)
            s.is_active = False
            await db.commit()
        r = await env.client.post("/auth2/refresh", json={
            "refresh_token": rt, "device_id": dev.id, **(await proof(env, dev, "refresh"))})
        assert r.status_code == 401

    async def test_lost_refresh_reply_does_not_log_out(self, env, monkeypatch):
        import app.core.redis as redis_mod

        store: dict = {}

        async def cache_set(key, value, expire=300):
            store[key] = value

        async def cache_get(key):
            return store.get(key)

        monkeypatch.setattr(redis_mod, "cache_set", cache_set)
        monkeypatch.setattr(redis_mod, "cache_get", cache_get)
        dev = DeviceKey()
        auth = await register(env, dev)
        old = auth["refresh_token"]
        r = await env.client.post("/auth2/refresh", json={
            "refresh_token": old, "device_id": dev.id, **(await proof(env, dev, "refresh"))})
        assert r.status_code == 200
        # The reply was lost (app closed mid-refresh): the phone still holds
        # the previous token. It renews the same session instead of failing.
        r2 = await env.client.post("/auth2/refresh", json={
            "refresh_token": old, "device_id": dev.id, **(await proof(env, dev, "refresh"))})
        assert r2.status_code == 200, r2.text
        r3 = await env.client.post("/auth/refresh", json={"refresh_token": r2.json()["refresh_token"]})
        assert r3.status_code == 200
        # Outside the window (key gone) the old token is refused.
        store.clear()
        r4 = await env.client.post("/auth2/refresh", json={
            "refresh_token": old, "device_id": dev.id, **(await proof(env, dev, "refresh"))})
        assert r4.status_code == 401

    async def test_iphone_suspended_mid_refresh_hours_later(self, env, monkeypatch):
        """Owner 05-12: iPhone suspends the app right after a renewal goes
        out; the phone comes back hours later (no 2-minute cache left) with
        the token it presented. It is renewed, not logged out — and once the
        newer token has been used, the older one is refused."""
        import app.core.redis as redis_mod

        async def nothing(*_a, **_k):
            return None

        monkeypatch.setattr(redis_mod, "cache_set", nothing)
        monkeypatch.setattr(redis_mod, "cache_get", nothing)
        dev = DeviceKey()
        auth = await register(env, dev)
        held = auth["refresh_token"]

        async def renew(token):
            return await env.client.post("/auth2/refresh", json={
                "refresh_token": token, "device_id": dev.id,
                **(await proof(env, dev, "refresh"))})

        lost = await renew(held)  # the reply never reaches the phone
        assert lost.status_code == 200
        again = await renew(held)  # hours later, same token
        assert again.status_code == 200, again.text
        assert (await renew(lost.json()["refresh_token"])).status_code == 401
        fresh = again.json()["refresh_token"]
        used = await renew(fresh)  # the phone uses the new token
        assert used.status_code == 200
        assert (await renew(held)).status_code == 401
        assert (await renew(used.json()["refresh_token"])).status_code == 200
        async with env.factory() as db:
            assert len((await db.execute(select(UserSession))).scalars().all()) == 1


class TestGoogleOnIphone:
    """Owner 05-12: Google sign-in on iPhone — the ID token may carry the
    iOS OAuth client as its audience; any other audience is refused."""

    async def test_ios_client_audience_accepted_other_refused(self, env, issuer):
        ios = social_auth.settings.GOOGLE_IOS_CLIENT_ID
        assert ios and ios != social_auth.settings.GOOGLE_WEB_CLIENT_ID
        ok = await social_auth.verify_google(issuer.token(_google_claims(sub="g-ios", aud=ios)))
        assert ok.subject == "g-ios"
        with pytest.raises(social_auth.SocialTokenError):
            await social_auth.verify_google(issuer.token(_google_claims(
                sub="g-x", aud="999-other.apps.googleusercontent.com")))

    async def test_ios_sdk_own_nonce_is_not_compared_with_ours(self, env, issuer):
        """The iOS Google SDK (AppAuth) writes its own random nonce into the
        ID token; that used to reject every iPhone sign-in."""
        ios = social_auth.settings.GOOGLE_IOS_CLIENT_ID
        tok = issuer.token(_google_claims(sub="g-ios2", aud=ios, nonce="sdk-random-nonce"))
        ok = await social_auth.verify_google(tok, "our-server-nonce")
        assert ok.subject == "g-ios2"
        with pytest.raises(social_auth.SocialTokenError):
            await social_auth.verify_google(issuer.token(_google_claims(
                sub="g-old", aud=ios, iat=int(time.time()) - 7200, exp=int(time.time()) - 3600)))


class TestSocialSameEmail:
    """Owner 05-12: account made with Apple (fyona.dev@…); Google with the SAME
    verified email on a second phone must reach that account through the new
    device verification — never «enter a phone number» / «number taken»."""

    async def _account_with_email(self, env, email):
        primary = DeviceKey()
        await register(env, primary)
        async with env.factory() as db:
            user = (await db.execute(select(User).where(User.phone_e164 == PHONE))).scalar_one()
            user.email, user.email_verified = email, True
            await db.commit()
            return user.id

    async def test_google_same_verified_email_goes_to_device_verification(self, env, issuer):
        uid = await self._account_with_email(env, "Owner.Dev@gmail.com")
        new = DeviceKey()
        claims = _google_claims(sub="g-same", email="owner.dev@gmail.com")
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(claims), "device": new.payload()})
        assert r.status_code == 202, r.text
        body = r.json()
        assert body["needs_verification"] and "needs_phone" not in body
        assert "device" in body["options"] and body["primary_device"]
        # Not linked before the verification succeeds.
        async with env.factory() as db:
            assert (await db.execute(select(AuthIdentity).where(
                AuthIdentity.provider == "google"))).scalar_one_or_none() is None

        async def from_wa(start):
            return env.wa.last_code

        _s, r = await _verify_new_device(env, new, body["verification_id"], "whatsapp", from_wa)
        assert r.status_code == 200, r.text
        assert _s["phone_hint"].startswith("+9") and _s["phone_hint"].endswith(PHONE[-2:])
        async with env.factory() as db:
            ident = (await db.execute(select(AuthIdentity).where(
                AuthIdentity.provider == "google"))).scalar_one()
            assert ident.user_id == uid and ident.subject == "g-same"
        # Next time on that (now trusted) phone: straight in.
        n = await nonce(env, new)
        r = await env.client.post("/auth2/social", json={
            "provider": "google", "id_token": issuer.token(claims), "device": new.payload(),
            "nonce": n, "signature": new.sign(n, "social")})
        assert r.status_code == 200 and r.json()["access_token"]

    async def test_unverified_or_other_email_never_links(self, env, issuer):
        await self._account_with_email(env, "owner.dev@gmail.com")
        for claims in (_google_claims(sub="g-a", email="owner.dev@gmail.com", email_verified=False),
                       _google_claims(sub="g-b", email="someone.else@gmail.com")):
            r = await env.client.post("/auth2/social", json={
                "provider": "google", "id_token": issuer.token(claims),
                "device": DeviceKey().payload()})
            assert r.status_code == 200 and r.json()["needs_phone"] is True


class TestPasswordChangeSessions:
    """Owner 05-12: main device stays signed in (notice only); opt-in
    «sign out of all devices» ends every session, main included."""

    async def _second(self, env, dev):
        r = await _login(env, dev, signed=False)

        async def from_wa(start):
            return env.wa.last_code

        _s, r = await _verify_new_device(env, dev, r.json()["verification_id"], "whatsapp", from_wa)
        assert r.status_code == 200, r.text
        return r.json()

    async def test_keep_main_then_sign_out_all(self, env):
        main = DeviceKey()
        t_main = await register(env, main)
        b, c = DeviceKey(), DeviceKey()
        t_b = await self._second(env, b)
        t_c = await self._second(env, c)
        me = lambda t, d: env.client.get("/auth/me", headers=auth_headers(t, d))  # noqa: E731
        r = await env.client.post("/auth/change-password", headers=auth_headers(t_c, c), json={
            "current_password": PASSWORD, "new_password": "N3w-Str0ng-Pass!"})
        assert r.status_code == 200 and r.json()["logout_all"] is False, r.text
        assert (await me(t_main, main)).status_code == 200   # main stays
        assert (await me(t_c, c)).status_code == 200         # the changer stays
        assert (await me(t_b, b)).status_code == 401         # other device out
        r = await env.client.post("/auth/change-password", headers=auth_headers(t_main, main), json={
            "current_password": "N3w-Str0ng-Pass!", "new_password": "Th1rd-Str0ng-Pass!",
            "sign_out_all": True})
        assert r.status_code == 200 and r.json()["logout_all"] is True, r.text
        assert (await me(t_main, main)).status_code == 401
        assert (await me(t_c, c)).status_code == 401


def test_phone_hint_first_digit_and_last_two():
    from app.api.v1.auth2 import phone_hint

    assert phone_hint("+967736486492") == "+9" + "•" * 9 + "92"
    assert phone_hint(None) is None and phone_hint("+12") is None


class TestAccountDeleteNoPassword:
    async def test_trusted_device_deletes_without_password_wrong_one_refused(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        r = await env.client.post("/auth2/account/delete", json={
            "password": "wrong-Passw0rd!", **(await proof(env, dev, "account_delete"))},
            headers=auth_headers(auth, dev))
        assert r.status_code == 401
        r = await env.client.post("/auth2/account/delete", json={
            **(await proof(env, DeviceKey(), "account_delete"))},
            headers=auth_headers(auth, dev))
        assert r.status_code in (401, 403)  # another device's key: refused
        r = await env.client.post("/auth2/account/delete", json={
            **(await proof(env, dev, "account_delete"))}, headers=auth_headers(auth, dev))
        assert r.status_code == 200, r.text


class TestStoreReviewAccount:
    """Owner 11-12: the account Google/Apple reviewers use signs in on any
    device without a code and is never refused for the device cap. Only the
    numbers listed in STORE_REVIEW_PHONES on the server are concerned."""

    async def test_new_device_signs_in_straight_away(self, env, monkeypatch):
        await register(env, DeviceKey(name="Owner phone"))
        monkeypatch.setenv("STORE_REVIEW_PHONES", PHONE)
        r = await _login(env, DeviceKey(name="Reviewer tablet"))
        assert r.status_code == 200, r.text
        assert r.json()["device"]["trusted"] is True
        # still needs the right password and a real device key
        assert (await _login(env, DeviceKey(), password="Wrong-pass-123")).status_code == 401
        assert (await _login(env, DeviceKey(), signed=False)).status_code == 202

    async def test_other_accounts_still_verify(self, env, monkeypatch):
        await register(env, DeviceKey())
        monkeypatch.setenv("STORE_REVIEW_PHONES", PHONE2)
        r = await _login(env, DeviceKey())
        assert r.status_code == 202 and r.json()["needs_verification"]

    async def test_device_cap_makes_room(self, env, monkeypatch):
        monkeypatch.setattr(env.settings, "MAX_ACTIVE_SESSIONS", 1)
        monkeypatch.setenv("STORE_REVIEW_PHONES", PHONE)
        await register(env, DeviceKey())
        r = await _login(env, DeviceKey(name="Second reviewer device"))
        assert r.status_code == 200, r.text

    async def test_signin_keeps_both_sections_ready(self, env, monkeypatch):
        from datetime import datetime, timedelta, timezone

        from app.domain.entities.auth_entities import Organization
        from app.domain.services.section_entitlements import active_subscriptions

        r = await env.client.post("/auth2/register", json={
            "full_name": "Google Play Review", "phone_e164": PHONE, "password": PASSWORD,
            "device": (dev := DeviceKey()).payload(), **(await proof(env, dev, "register"))})
        assert r.status_code == 200, r.text
        monkeypatch.setenv("STORE_REVIEW_PHONES", PHONE)
        for _ in range(2):  # a second sign-in must not stack another year
            assert (await _login(env, DeviceKey())).status_code == 200
        async with env.factory() as db:
            user = (await db.execute(select(User))).scalar_one()
            org = await db.get(Organization, user.organization_id)
            premium = active_subscriptions(org)["premium"]
            end = datetime.fromisoformat(premium["end_date"])
            left = end - datetime.now(timezone.utc)
            assert timedelta(days=364) < left <= timedelta(days=366)
            assert user.phone_verified_at is not None and user.preferred_usage_mode == "both"
