"""Verification after payment (owner, 04-12).

* Signup and browsing plans: no code, no message.
* A paid subscription (electronic or an approved receipt) → the number is
  verified once; until then the server refuses the paid section (Personal /
  Business API and the signed branch context) and keeps the subscription.
* A wrong code never cancels anything; the number can be corrected safely.
* Verified accounts are never asked again; older accounts are untouched.
* Non-subscribers: a new device signs in with the password (no message).
* Verified accounts on a new device: device → WhatsApp → retry → SMS last.
"""

from datetime import timedelta
from uuid import UUID

import pytest
from sqlalchemy import select

from app.domain.entities.auth_entities import Organization, User
from app.domain.services import section_entitlements
from app.domain.services.otp import engine
from app.domain.services.otp.providers import SendResult

from tests.unit.auth2_support import (  # noqa: F401
    PASSWORD,
    PHONE,
    PHONE2,
    DeviceKey,
    auth_headers,
    drain,
    env,
    proof,
    register,
)


async def _signup(env, dev, phone=PHONE):
    r = await env.client.post("/auth2/register", json={
        "full_name": "مشترك جديد", "phone_e164": phone, "password": PASSWORD,
        "device": dev.payload(), **(await proof(env, dev, "register"))})
    return r


async def _user(env, phone=PHONE) -> User:
    async with env.factory() as db:
        return (await db.execute(select(User).where(User.phone_e164 == phone))).scalar_one()


async def _pay(env, user_id, plan="business"):
    """A confirmed paid subscription (Stripe or an admin-approved receipt
    both end in section_entitlements.activate)."""
    async with env.factory() as db:
        user = await db.get(User, user_id)
        org = await db.get(Organization, user.organization_id)
        section_entitlements.activate(org, plan, days=30)
        await db.commit()


async def _subscriptions(env, user_id):
    async with env.factory() as db:
        user = await db.get(User, user_id)
        org = await db.get(Organization, user.organization_id)
        return section_entitlements.subscriptions(org)


async def _state(env, tokens, dev):
    r = await env.client.get("/auth2/account/verification", headers=auth_headers(tokens, dev))
    assert r.status_code == 200, r.text
    return r.json()


async def _start_verify(env, tokens, dev, **extra):
    return await env.client.post("/auth2/account/verify/start", headers=auth_headers(tokens, dev),
                                 json={**extra, **(await proof(env, dev, "account_verify"))})


async def _branch_select(env, tokens, dev):
    return await env.client.post("/branches/select", headers=auth_headers(tokens, dev), json={})


def _code_of(r) -> str:
    detail = r.json().get("detail")
    return detail.get("code") if isinstance(detail, dict) else str(detail)


class TestSignupWithoutCode:
    async def test_signup_sends_nothing_and_signs_in(self, env):
        dev = DeviceKey()
        r = await _signup(env, dev)
        assert r.status_code == 200, r.text
        tokens = r.json()
        assert tokens["access_token"] and tokens["phone_verified"] is False
        await drain(env)
        assert env.wa.sent == [] and env.sms.sent == []
        state = await _state(env, tokens, dev)
        assert state == {"verified": False, "required": False, "paid_sections": [],
                         "phone_e164": PHONE}

    async def test_business_shows_the_users_own_name(self, env):
        # Owner, 04-12: no «منظمة» before the name.
        r = await _signup(env, DeviceKey())
        assert r.status_code == 200, r.text
        user = await _user(env)
        async with env.factory() as db:
            org = await db.get(Organization, user.organization_id)
        assert org.name == "مشترك جديد"

    async def test_signup_needs_the_device_key(self, env):
        dev = DeviceKey()
        r = await env.client.post("/auth2/register", json={
            "full_name": "x y", "phone_e164": PHONE, "password": PASSWORD,
            "device": dev.payload(), **(await proof(env, DeviceKey(), "register"))})
        assert r.status_code == 401 and _code_of(r) == "invalid_device_proof"

    async def test_number_of_another_account_is_refused(self, env):
        await register(env, DeviceKey())
        r = await _signup(env, DeviceKey())
        assert r.status_code == 409 and _code_of(r) == "phone_taken"

    async def test_no_code_for_a_non_subscriber(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        r = await _start_verify(env, tokens, dev)
        assert r.status_code == 409 and _code_of(r) == "verification_not_needed"
        await drain(env)
        assert env.wa.sent == [] and env.sms.sent == []

    async def test_non_subscriber_new_device_signs_in_with_the_password(self, env):
        await _signup(env, DeviceKey())
        other = DeviceKey(name="iPhone")
        r = await env.client.post("/auth2/login", json={
            "phone_e164": PHONE, "password": PASSWORD, "device": other.payload(),
            **(await proof(env, other, "login"))})
        assert r.status_code == 200, r.text
        assert r.json()["access_token"]
        await drain(env)
        assert env.wa.sent == [] and env.sms.sent == []
        # A wrong password is still refused.
        r = await env.client.post("/auth2/login", json={
            "phone_e164": PHONE, "password": "Wrong-Passw0rd!", "device": other.payload(),
            **(await proof(env, other, "login"))})
        assert r.status_code == 401


class TestAfterPayment:
    async def test_paid_but_unverified_is_refused_by_the_server(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        user = await _user(env)
        await _pay(env, user.id, "premium")
        state = await _state(env, tokens, dev)
        assert state["required"] and state["paid_sections"] == ["business", "personal"]
        r = await env.client.get("/personal/finance/stats", headers=auth_headers(tokens, dev))
        assert r.status_code == 403 and _code_of(r) == "phone_verification_required"
        r = await _branch_select(env, tokens, dev)
        assert r.status_code == 403 and _code_of(r) == "phone_verification_required"
        # The subscription itself is untouched.
        assert "premium" in await _subscriptions(env, user.id)
        # The app learns it from the status it already polls.
        r = await env.client.get("/subscription/status", headers=auth_headers(tokens, dev))
        assert r.status_code == 200, r.text
        body = r.json().get("data", r.json())
        assert body["account_verification"] == {"verified": False, "required": True}

    async def test_verify_once_then_everything_opens(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        user = await _user(env)
        await _pay(env, user.id, "business")
        r = await _start_verify(env, tokens, dev)
        assert r.status_code == 200, r.text
        cid = r.json()["challenge_id"]
        await drain(env)
        assert len(env.wa.sent) == 1 and env.wa.sent[0]["to"] == PHONE
        r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                  json={"challenge_id": cid, "code": env.wa.last_code})
        assert r.status_code == 200, r.text
        assert r.json()["verified"] is True and r.json()["corrected"] is False
        assert (await _user(env)).phone_verified_at is not None
        state = await _state(env, tokens, dev)
        assert state["verified"] and not state["required"]
        r = await env.client.get("/subscription/status", headers=auth_headers(tokens, dev))
        body = r.json().get("data", r.json())
        assert body["account_verification"] == {"verified": True, "required": False}
        r = await _branch_select(env, tokens, dev)
        assert _code_of(r) != "phone_verification_required"
        # Never asked again (renewal, moving between sections).
        await _pay(env, user.id, "premium")
        r = await _start_verify(env, tokens, dev)
        assert r.status_code == 409 and _code_of(r) == "already_verified"
        assert len(env.wa.sent) == 1

    async def test_wrong_codes_keep_the_subscription_and_allow_a_new_code(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        user = await _user(env)
        await _pay(env, user.id, "business")
        cid = (await _start_verify(env, tokens, dev)).json()["challenge_id"]
        await drain(env)
        for _ in range(5):
            r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                      json={"challenge_id": cid, "code": "000000"})
        assert r.status_code == 423
        assert "business" in await _subscriptions(env, user.id)
        assert (await _user(env)).phone_verified_at is None
        r = await _start_verify(env, tokens, dev)
        assert r.status_code == 200, r.text

    async def test_correcting_the_number_safely(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        user = await _user(env)
        await _pay(env, user.id, "personal")
        r = await _start_verify(env, tokens, dev, phone_e164=PHONE2)
        assert r.status_code == 200, r.text
        await drain(env)
        assert env.wa.sent[-1]["to"] == PHONE2
        r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                  json={"challenge_id": r.json()["challenge_id"],
                                        "code": env.wa.last_code})
        assert r.status_code == 200 and r.json()["corrected"] is True
        fixed = await _user(env, PHONE2)
        assert fixed.id == user.id and fixed.phone_verified_at is not None

    async def test_a_number_owned_by_another_account_cannot_be_taken(self, env):
        await register(env, DeviceKey(), phone=PHONE2)
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        await _pay(env, (await _user(env)).id, "business")
        r = await _start_verify(env, tokens, dev, phone_e164=PHONE2)
        assert r.status_code == 409 and _code_of(r) == "phone_taken"
        await drain(env)
        assert all(m["to"] != PHONE2 or m is env.wa.sent[0] for m in env.wa.sent)

    async def test_whatsapp_failure_falls_back_to_sms(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        await _pay(env, (await _user(env)).id, "business")
        env.wa.results = [SendResult(ok=False, error_code="131026", permanent=True)]
        cid = (await _start_verify(env, tokens, dev)).json()["challenge_id"]
        await drain(env)
        assert len(env.sms.sent) == 1
        r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                  json={"challenge_id": cid, "code": env.sms.last_code})
        assert r.status_code == 200, r.text

    async def test_the_code_is_bound_to_its_account(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        await _pay(env, (await _user(env)).id, "business")
        cid = (await _start_verify(env, tokens, dev)).json()["challenge_id"]
        await drain(env)
        code = env.wa.last_code
        other = DeviceKey()
        other_tokens = (await _signup(env, other, phone="+966561234567")).json()
        r = await env.client.post("/auth2/account/verify",
                                  headers=auth_headers(other_tokens, other),
                                  json={"challenge_id": cid, "code": code})
        assert r.status_code == 404


class TestOwnershipAndOlderAccounts:
    async def test_password_reset_by_code_proves_the_number(self, env):
        """Same device that made the account: same person, same account."""
        dev = DeviceKey()
        await _signup(env, dev)
        before = await _user(env)
        r = await env.client.post("/auth2/password/forgot", json={
            "phone_e164": PHONE, "device": dev.payload()})
        assert r.status_code == 200, r.text
        await drain(env)
        r = await env.client.post("/auth2/password/reset", json={
            "challenge_id": r.json()["challenge_id"], "code": env.wa.last_code,
            "new_password": "N3w-Passw0rd!x", **(await proof(env, dev, "password_reset"))})
        assert r.status_code == 200, r.text
        assert not r.json().get("reclaimed")
        after = await _user(env)
        assert after.id == before.id and after.phone_verified_at is not None

    async def test_older_accounts_are_never_put_behind_a_code(self, env):
        dev = DeviceKey()
        tokens = await register(env, dev)  # signed up with a code
        user = await _user(env)
        await _pay(env, user.id, "business")
        assert (await _state(env, tokens, dev))["verified"] is True
        r = await _branch_select(env, tokens, dev)
        assert _code_of(r) != "phone_verification_required"

    async def test_accounts_before_the_cutover_are_untouched(self, env):
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        async with env.factory() as db:
            user = (await db.execute(select(User).where(User.phone_e164 == PHONE))).scalar_one()
            user.created_at = user.created_at - timedelta(days=30)
            await db.commit()
        await _pay(env, user.id, "business")
        assert (await _state(env, tokens, dev))["verified"] is True


class TestNewDeviceSmsLast:
    async def _new_device_challenge(self, env, fail_whatsapp=False):
        await register(env, DeviceKey())
        env.wa.sent.clear()
        if fail_whatsapp:
            env.wa.results = [SendResult(ok=False, error_code="131026", permanent=True)]
        other = DeviceKey(name="Tablet")
        r = await env.client.post("/auth2/login", json={
            "phone_e164": PHONE, "password": PASSWORD, "device": other.payload(),
            **(await proof(env, other, "login"))})
        assert r.status_code == 202, r.text
        assert r.json()["options"] == ["device", "whatsapp"]
        r = await env.client.post("/auth2/login/verify/start", json={
            "verification_id": r.json()["verification_id"], "channel": "whatsapp"})
        assert r.status_code == 200, r.text
        await drain(env)
        return UUID(r.json()["challenge_id"])

    async def _ask_sms(self, env, cid):
        return await env.client.post("/auth2/otp/resend",
                                     json={"challenge_id": str(cid), "channel": "sms"})

    async def test_sms_only_after_whatsapp_and_a_retry(self, env):
        cid = await self._new_device_challenge(env)
        r = await env.client.post("/auth2/login/verify/start", json={
            "verification_id": "x", "channel": "sms"})
        assert r.status_code in (401, 409)
        # First WhatsApp not delivered by the deadline: retry, not SMS yet.
        env.clock.advance(60)
        await drain(env)
        assert (await self._ask_sms(env, cid)).status_code == 409
        r = await env.client.post("/auth2/otp/resend",
                                  json={"challenge_id": str(cid), "channel": "whatsapp"})
        assert r.status_code == 200, r.text
        await drain(env)
        assert len(env.wa.sent) == 2
        # The retry did not arrive either: now SMS, last.
        env.clock.advance(60)
        await drain(env)
        r = await self._ask_sms(env, cid)
        assert r.status_code == 200, r.text
        await drain(env)
        assert len(env.sms.sent) == 1
        assert (await self._ask_sms(env, cid)).status_code == 409  # one SMS only

    async def test_never_an_automatic_sms_for_a_new_device(self, env):
        cid = await self._new_device_challenge(env, fail_whatsapp=True)
        env.clock.advance(120)
        await drain(env)
        assert env.sms.sent == []
        async with env.factory() as db:
            assert (await engine.get(db, cid)).sms_sent is False


async def _reset_from(env, dev, phone=PHONE, password="N3w-Passw0rd!x"):
    r = await env.client.post("/auth2/password/forgot", json={
        "phone_e164": phone, "device": dev.payload()})
    assert r.status_code == 200, r.text
    await drain(env)
    return await env.client.post("/auth2/password/reset", json={
        "challenge_id": r.json()["challenge_id"], "code": env.wa.last_code,
        "new_password": password, **(await proof(env, dev, "password_reset"))})


class TestAccountSecurity:
    """Owner, 04-12: typing a number never proves owning it."""

    async def test_two_signups_at_the_same_moment_make_one_account(self, env):
        import asyncio
        results = await asyncio.gather(_signup(env, DeviceKey()), _signup(env, DeviceKey()))
        codes = sorted(r.status_code for r in results)
        assert codes == [200, 409], [r.text for r in results]
        loser = next(r for r in results if r.status_code == 409)
        assert _code_of(loser) == "phone_taken"
        async with env.factory() as db:
            rows = (await db.execute(select(User).where(User.phone_e164 == PHONE))).scalars().all()
        assert len(rows) == 1

    async def test_the_real_owner_reclaims_the_number_without_the_other_data(self, env):
        squatter_dev = DeviceKey()
        squatter_tokens = (await _signup(env, squatter_dev)).json()
        squatter = await _user(env)
        await _pay(env, squatter.id, "business")
        owner_dev = DeviceKey()
        r = await _reset_from(env, owner_dev)
        assert r.status_code == 200, r.text
        assert r.json()["reclaimed"] is True and r.json()["access_token"]
        owner = await _user(env)
        assert owner.id != squatter.id, "a new account, not the other's"
        assert owner.phone_verified_at is not None
        assert owner.organization_id != squatter.organization_id
        assert owner.full_name != "مشترك جديد"
        assert await _subscriptions(env, owner.id) == {}, "nothing of the other shows"
        async with env.factory() as db:
            old = await db.get(User, squatter.id)
            assert old.phone_e164 is None and old.phone_verified_at is None
        assert await _subscriptions(env, squatter.id), "the other keeps its own"
        r = await env.client.get("/auth2/account/verification",
                                 headers=auth_headers(squatter_tokens, squatter_dev))
        assert r.status_code == 401, "the other is signed out everywhere"
        r = await env.client.post("/auth2/login", json={
            "phone_e164": PHONE, "password": PASSWORD, "device": squatter_dev.payload()})
        assert r.status_code in (401, 202) and "access_token" not in r.json()

    async def test_a_verified_account_is_never_reclaimed(self, env):
        verified = await register(env, DeviceKey())
        before = await _user(env)
        r = await _reset_from(env, DeviceKey())
        assert r.status_code == 200, r.text
        assert not r.json().get("reclaimed")
        assert (await _user(env)).id == before.id
        assert verified["access_token"]

    async def test_paid_user_takes_their_number_from_an_unverified_holder(self, env):
        holder_dev = DeviceKey()
        await _signup(env, holder_dev, phone=PHONE2)
        holder = await _user(env, PHONE2)
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        payer = await _user(env)
        await _pay(env, payer.id, "personal")
        r = await _start_verify(env, tokens, dev, phone_e164=PHONE2)
        assert r.status_code == 200, r.text
        await drain(env)
        r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                  json={"challenge_id": r.json()["challenge_id"],
                                        "code": env.wa.last_code})
        assert r.status_code == 200, r.text
        assert (await _user(env, PHONE2)).id == payer.id
        async with env.factory() as db:
            assert (await db.get(User, holder.id)).phone_e164 is None
        assert await _subscriptions(env, payer.id), "the subscription stays"

    async def test_wrong_code_never_takes_a_number(self, env):
        await _signup(env, DeviceKey(), phone=PHONE2)
        dev = DeviceKey()
        tokens = (await _signup(env, dev)).json()
        await _pay(env, (await _user(env)).id, "personal")
        r = await _start_verify(env, tokens, dev, phone_e164=PHONE2)
        await drain(env)
        r = await env.client.post("/auth2/account/verify", headers=auth_headers(tokens, dev),
                                  json={"challenge_id": r.json()["challenge_id"], "code": "000000"})
        assert r.status_code >= 400
        async with env.factory() as db:
            held = (await db.execute(select(User).where(User.phone_e164 == PHONE2))).scalar_one()
        assert held.phone_verified_at is None and held.id != (await _user(env)).id

    async def test_reclaimed_account_stays_behind_verification(self, env):
        from app.domain.services import auth2_service as a2
        await _signup(env, DeviceKey())
        squatter = await _user(env)
        await _reset_from(env, DeviceKey())
        async with env.factory() as db:
            old = await db.get(User, squatter.id)
            assert a2.verification_pending(old), "no paid section without its own number"

