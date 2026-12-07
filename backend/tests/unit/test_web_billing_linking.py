"""Company site linked to the app account (owner, 07-12).

* A number already proved in the app is recognised at once: no code on the
  site, and such a token never shows the account's name.
* A number without an account pays too: the plan waits on the number and
  opens with the account that later PROVES it -- never for one that only
  typed it in.
* Prices are read live; the charge is the plan's price at that moment.
* Card fields (Stripe Elements): one open PaymentIntent per plan and price,
  card only, and one payment activates once whichever of the webhook and
  the site's own confirmation comes first.
"""

from types import SimpleNamespace
from uuid import uuid4

import pytest
from sqlalchemy import select

from app.domain.entities.auth_entities import Organization, User
from app.domain.entities.payment_entities import Plan, StripePayment, WebPrepaidSubscription
from app.domain.services import section_entitlements
from app.domain.services import web_checkout
from app.domain.services.web_checkout import WebCheckout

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

BROWSER = "b" + uuid4().hex[:20]


class FakeStripe:
    """Just enough of the SDK: intents are created open and succeed when
    the test says the card was accepted."""

    def __init__(self):
        self.intents: dict = {}
        self.created: list = []
        fake = self

        class PaymentIntent:
            @staticmethod
            def create(**kw):
                fake.created.append(kw)
                pid = f"pi_test_{len(fake.created)}"
                obj = SimpleNamespace(
                    id=pid, client_secret=f"{pid}_secret_x", status="requires_payment_method",
                    amount=kw["amount"], currency=kw["currency"], metadata=dict(kw["metadata"]),
                    payment_intent=None, customer=None, subscription=None)
                fake.intents[pid] = obj
                return obj

            @staticmethod
            def retrieve(pid):
                return fake.intents[pid]

        self.PaymentIntent = PaymentIntent

    def succeed(self, pid):
        self.intents[pid].status = "succeeded"


@pytest.fixture
def pay(env, monkeypatch):
    from app.core import database
    from app.core.config import settings

    fake = FakeStripe()

    async def _stripe(self):
        return fake

    async def _enabled(self):
        return True

    monkeypatch.setattr(WebCheckout, "_stripe", _stripe)
    monkeypatch.setattr(WebCheckout, "_enabled", _enabled)
    monkeypatch.setattr(settings, "STRIPE_PUBLISHABLE_KEY", "pk_test_abc")
    monkeypatch.setattr(settings, "STRIPE_MODE", "test")
    monkeypatch.setattr(settings, "WEB_BILLING_ELEMENTS", True)
    monkeypatch.setattr(database, "async_session_factory", env.factory)
    return fake


async def _start(env, phone=PHONE):
    return await env.client.post("/web-billing/start", json={"phone": phone, "browser_id": BROWSER})


async def _plans(env, currency="usd"):
    r = await env.client.get("/web-billing/plans", params={"currency": currency})
    assert r.status_code == 200, r.text
    return {p["key"]: p for p in r.json()["plans"]}, r.json()


async def _signup(env, dev, phone=PHONE):
    r = await env.client.post("/auth2/register", json={
        "full_name": "مشترك جديد", "phone_e164": phone, "password": PASSWORD,
        "device": dev.payload(), **(await proof(env, dev, "register"))})
    assert r.status_code == 200, r.text
    return r.json()


async def _user(env, phone=PHONE) -> User:
    async with env.factory() as db:
        return (await db.execute(select(User).where(User.phone_e164 == phone))).scalar_one()


async def _active(env, phone=PHONE) -> dict:
    user = await _user(env, phone)
    async with env.factory() as db:
        org = await db.get(Organization, user.organization_id)
        return section_entitlements.active_subscriptions(org)


def _bearer(token):
    return {"Authorization": f"Bearer {token}"}


class TestRecognisedNumber:
    async def test_proved_number_needs_no_code_and_hides_the_name(self, env, pay):
        await register(env, DeviceKey())
        await drain(env)
        sent = (len(env.wa.sent), len(env.sms.sent))
        r = await _start(env)
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["status"] == "signed_in" and body["token"] and "challenge_id" not in body
        assert body["account"] == "user" and body["name"] is None
        await drain(env)
        assert (len(env.wa.sent), len(env.sms.sent)) == sent
        me = (await env.client.get("/web-billing/me", headers=_bearer(body["token"]))).json()
        assert me["account"] == "user" and me["name"] is None and me["active"] == []
        # Still not an access token.
        assert (await env.client.get("/auth/me", headers=_bearer(body["token"]))).status_code == 401

    async def test_unproved_number_still_gets_a_code(self, env, pay):
        await _signup(env, DeviceKey())
        body = (await _start(env)).json()
        assert "token" not in body and body["challenge_id"]

    async def test_current_plan_is_shown(self, env, pay):
        await register(env, DeviceKey())
        user = await _user(env)
        async with env.factory() as db:
            org = await db.get(Organization, user.organization_id)
            section_entitlements.activate(org, "business", days=40)
            await db.commit()
        body = (await _start(env)).json()
        assert [a["key"] for a in body["active"]] == ["business"] and body["active"][0]["ends_at"]


class TestLivePrices:
    async def test_admin_price_change_shows_at_once(self, env, pay):
        plans, raw = await _plans(env)
        assert raw["pay_ui"] == "elements" and set(plans) == {"personal", "business", "premium"}
        async with env.factory() as db:
            plan = await db.get(Plan, __import__("uuid").UUID(plans["business"]["id"]))
            plan.price_yearly = 17.25
            await db.commit()
        plans, _ = await _plans(env)
        assert plans["business"]["amount"] == 17.25

    async def test_charge_is_the_price_at_that_moment(self, env, pay):
        await register(env, DeviceKey())
        token = (await _start(env)).json()["token"]
        plans, _ = await _plans(env)
        async with env.factory() as db:
            plan = await db.get(Plan, __import__("uuid").UUID(plans["business"]["id"]))
            plan.price_yearly = 21.5
            await db.commit()
        r = await env.client.post("/web-billing/intent", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"], "currency": "usd"})
        assert r.status_code == 200, r.text
        assert r.json()["amount"] == 21.5 and pay.created[-1]["amount"] == 2150

    async def test_switch_off_keeps_stripe_checkout(self, env, pay, monkeypatch):
        monkeypatch.setattr(env.settings, "WEB_BILLING_ELEMENTS", False)
        plans, raw = await _plans(env)
        assert raw["pay_ui"] == "checkout"
        await register(env, DeviceKey())
        token = (await _start(env)).json()["token"]
        r = await env.client.post("/web-billing/intent", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"]})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "elements_unavailable"


class TestCardFields:
    async def _intent(self, env, token, plan_id):
        r = await env.client.post("/web-billing/intent", headers=_bearer(token),
                                  json={"plan_id": plan_id, "currency": "usd"})
        assert r.status_code == 200, r.text
        return r.json()

    async def test_card_only_intent_reused_then_activated_once(self, env, pay):
        await register(env, DeviceKey())
        token = (await _start(env)).json()["token"]
        plans, _ = await _plans(env)
        first = await self._intent(env, token, plans["business"]["id"])
        assert first["status"] == "ready" and first["publishable_key"] == "pk_test_abc"
        assert first["client_secret"].startswith("pi_test_1_secret")
        kw = pay.created[0]
        assert kw["payment_method_types"] == ["card"] and "customer" not in kw
        assert "receipt_email" not in kw and kw["metadata"]["fyona_channel"] == "web"
        # Reload / back and forth: the same open payment, never a second one.
        again = await self._intent(env, token, plans["business"]["id"])
        assert again["payment_intent"] == first["payment_intent"] and len(pay.created) == 1

        # Not paid yet: nothing opens.
        r = await env.client.get("/web-billing/payment", headers=_bearer(token),
                                 params={"payment_intent": first["payment_intent"]})
        assert r.json()["status"] == "pending" and await _active(env) == {}

        pay.succeed(first["payment_intent"])
        r = await env.client.get("/web-billing/payment", headers=_bearer(token),
                                 params={"payment_intent": first["payment_intent"]})
        assert r.status_code == 200, r.text
        assert r.json()["status"] == "paid"
        assert [a["key"] for a in r.json()["active"]] == ["business"]
        end = (await _active(env))["business"]["end_date"]

        # The webhook for the same payment arrives later: nothing is added.
        async with env.factory() as db:
            await WebCheckout(db)._on_payment_intent_succeeded(pay.intents[first["payment_intent"]], "evt_1")
        assert (await _active(env))["business"]["end_date"] == end
        async with env.factory() as db:
            rows = (await db.execute(select(StripePayment))).scalars().all()
        assert [r.status for r in rows] == ["paid"]

        # A paid payment is never offered again: the next one is a new intent.
        third = await self._intent(env, token, plans["business"]["id"])
        assert third["payment_intent"] != first["payment_intent"]

    async def test_other_numbers_payment_is_not_visible(self, env, pay):
        await register(env, DeviceKey())
        token = (await _start(env)).json()["token"]
        plans, _ = await _plans(env)
        mine = await self._intent(env, token, plans["personal"]["id"])
        other = (await _start(env, PHONE2)).json()["token"]
        r = await env.client.get("/web-billing/payment", headers=_bearer(other),
                                 params={"payment_intent": mine["payment_intent"]})
        assert r.status_code == 404

    async def test_premium_holder_cannot_buy_a_single_section(self, env, pay):
        await register(env, DeviceKey())
        user = await _user(env)
        async with env.factory() as db:
            org = await db.get(Organization, user.organization_id)
            section_entitlements.activate(org, "premium", days=40)
            await db.commit()
        token = (await _start(env)).json()["token"]
        plans, _ = await _plans(env)
        r = await env.client.post("/web-billing/intent", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"]})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "plan_included"
        assert pay.created == []


class TestNumberWithoutAccount:
    async def _prepay(self, env, pay, key="business", phone=PHONE):
        r = await _start(env, phone)
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["status"] == "signed_in" and body["account"] == "none" and body["name"] is None
        plans, _ = await _plans(env)
        r = await env.client.post("/web-billing/intent", headers=_bearer(body["token"]),
                                  json={"plan_id": plans[key]["id"], "currency": "usd"})
        assert r.status_code == 200, r.text
        pid = r.json()["payment_intent"]
        assert pay.created[-1]["metadata"]["fyona_channel"] == "web_prepaid"
        pay.succeed(pid)
        r = await env.client.get("/web-billing/payment", headers=_bearer(body["token"]),
                                 params={"payment_intent": pid})
        assert r.status_code == 200, r.text
        assert r.json()["status"] == "paid" and r.json()["prepaid"] is True
        assert r.json()["waiting"] == [{"key": key}]
        return body["token"], plans, pid

    async def test_plan_waits_on_the_number_and_is_not_sold_twice(self, env, pay):
        token, plans, pid = await self._prepay(env, pay)
        async with env.factory() as db:
            row = (await db.execute(select(WebPrepaidSubscription))).scalar_one()
        assert row.status == "paid" and row.phone_e164 == PHONE and row.claimed_user_id is None
        r = await env.client.post("/web-billing/intent", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"]})
        assert r.status_code == 409 and r.json()["detail"]["code"] == "already_prepaid"
        # The webhook for the same payment changes nothing.
        async with env.factory() as db:
            await WebCheckout(db)._on_payment_intent_succeeded(pay.intents[pid], "evt_p")
            rows = (await db.execute(select(WebPrepaidSubscription))).scalars().all()
        assert [r.status for r in rows] == ["paid"]

    async def test_typing_the_number_is_not_enough_proving_it_opens_the_plan(self, env, pay):
        token, _, _ = await self._prepay(env, pay, "premium")
        dev = DeviceKey()
        tokens = await _signup(env, dev)
        h = auth_headers(tokens, dev)
        # Signed up without a code: nothing opened, and the app is told to verify.
        assert await _active(env) == {}
        status = (await env.client.get("/subscription/status", headers=h)).json()
        box = (status.get("data") or status)["account_verification"]
        assert box == {"verified": False, "required": True}
        state = (await env.client.get("/auth2/account/verification", headers=h)).json()
        assert state["required"] is True and state["paid_sections"] == ["business", "personal"]
        # The old site token of the bare number is over: it has an account now.
        assert (await env.client.get("/web-billing/me", headers=_bearer(token))).status_code == 401

        r = await env.client.post("/auth2/account/verify/start", headers=h,
                                  json={"channel": "whatsapp", **(await proof(env, dev, "account_verify"))})
        assert r.status_code == 200, r.text
        await drain(env)
        r = await env.client.post("/auth2/account/verify", headers=h,
                                  json={"challenge_id": r.json()["challenge_id"], "code": env.wa.last_code})
        assert r.status_code == 200, r.text
        assert list(await _active(env)) == ["premium"]
        async with env.factory() as db:
            row = (await db.execute(select(WebPrepaidSubscription))).scalar_one()
            pays = (await db.execute(select(StripePayment))).scalars().all()
        user = await _user(env)
        assert row.status == "claimed" and row.claimed_user_id == user.id
        assert [(p.status, p.user_id) for p in pays] == [("paid", user.id)]
        # Asking again never opens it twice.
        end = (await _active(env))["premium"]["end_date"]
        await env.client.get("/subscription/status", headers=h)
        async with env.factory() as db:
            assert await WebCheckout(db).claim_prepaid(await db.get(User, user.id)) == 0
        assert (await _active(env))["premium"]["end_date"] == end

    async def test_account_made_with_a_code_opens_on_first_status(self, env, pay):
        await self._prepay(env, pay, "personal")
        dev = DeviceKey()
        tokens = await register(env, dev)  # register/start + verify: number proved
        r = await env.client.get("/subscription/status", headers=auth_headers(tokens, dev))
        assert r.status_code == 200, r.text
        assert list(await _active(env)) == ["personal"]

    async def test_another_number_gets_nothing(self, env, pay):
        await self._prepay(env, pay)
        dev = DeviceKey()
        tokens = await register(env, dev, phone=PHONE2)
        await env.client.get("/subscription/status", headers=auth_headers(tokens, dev))
        assert await _active(env, PHONE2) == {}


class TestActivationGuard:
    async def test_second_activation_of_one_payment_is_refused(self, env):
        async with env.factory() as db:
            svc = WebCheckout(db)
            assert await svc._begin_activation("pi_x") is True
            await db.commit()
        async with env.factory() as db:
            assert await WebCheckout(db)._begin_activation("pi_x") is False
            assert await WebCheckout(db)._begin_activation("pi_y") is True


def test_waiting_sections_helper_is_importable():
    assert callable(web_checkout.waiting_sections) and callable(web_checkout.claim_for_user)


class TestNumberWithoutAccountCheckout:
    """Same thing through Stripe Checkout (the form used while the card
    fields are switched off): the session carries the number's plan, and a
    completed session keeps it on the number."""

    async def test_checkout_session_for_a_bare_number(self, env, pay, monkeypatch):
        monkeypatch.setattr(env.settings, "WEB_BILLING_ELEMENTS", False)
        made = []

        class Session:
            @staticmethod
            def create(**kw):
                made.append(kw)
                return SimpleNamespace(id="cs_test_pre1", url="https://checkout.stripe.com/c/pay/cs_test_pre1",
                                       client_secret="cs_test_pre1_secret_x")

            @staticmethod
            def retrieve(sid):
                kw = made[-1]
                return SimpleNamespace(id=sid, status="complete", payment_status="paid",
                                       amount_total=kw["line_items"][0]["price_data"]["unit_amount"],
                                       currency=kw["line_items"][0]["price_data"]["currency"],
                                       payment_intent="pi_from_cs_1", metadata=dict(kw["metadata"]))

        pay.checkout = SimpleNamespace(Session=Session)
        token = (await _start(env)).json()["token"]
        plans, raw = await _plans(env)
        assert raw["pay_ui"] == "checkout"
        r = await env.client.post("/web-billing/checkout", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"], "currency": "usd", "ui": "embedded"})
        assert r.status_code == 200, r.text
        assert r.json()["client_secret"] == "cs_test_pre1_secret_x"
        kw = made[0]
        assert kw["ui_mode"] == "embedded" and "customer_email" not in kw
        assert kw["metadata"]["fyona_prepaid_id"] and kw["payment_intent_data"]["metadata"] == kw["metadata"]
        assert kw["line_items"][0]["price_data"]["unit_amount"] == round(plans["business"]["amount"] * 100)
        r = await env.client.get("/web-billing/payment", headers=_bearer(token),
                                 params={"session_id": "cs_test_pre1"})
        assert r.status_code == 200, r.text
        assert r.json()["status"] == "paid" and r.json()["prepaid"] is True
        async with env.factory() as db:
            row = (await db.execute(select(WebPrepaidSubscription))).scalar_one()
        assert row.status == "paid" and row.stripe_payment_intent_id == "pi_from_cs_1"
        # The account that proves the number gets it.
        dev = DeviceKey()
        tokens = await register(env, dev)
        await env.client.get("/subscription/status", headers=auth_headers(tokens, dev))
        assert list(await _active(env)) == ["business"]

    async def test_recognised_account_checkout_hides_its_email(self, env, pay, monkeypatch):
        from app.domain.services.payment_service import PaymentService

        monkeypatch.setattr(env.settings, "WEB_BILLING_ELEMENTS", False)
        seen = {}

        async def fake_checkout(self, user, org, plan_id, period="yearly", target_currency=None,
                                idempotency_key=None, *, success_url=None, cancel_url=None,
                                ui_mode="hosted", return_url=None, show_email=True):
            seen["show_email"] = show_email
            return {"checkout_url": "https://checkout.stripe.com/c/pay/x", "plan_name": "p",
                    "display_amount": 1, "display_currency": "USD"}

        monkeypatch.setattr(PaymentService, "create_checkout_session", fake_checkout)
        await register(env, DeviceKey())
        token = (await _start(env)).json()["token"]
        plans, _ = await _plans(env)
        r = await env.client.post("/web-billing/checkout", headers=_bearer(token),
                                  json={"plan_id": plans["business"]["id"]})
        assert r.status_code == 200 and seen["show_email"] is False


class TestClosedAppNotifications:
    """Owner 07-12: every notification reaches a closed app."""

    async def test_iphone_approval_is_a_visible_push_without_the_code(self, monkeypatch):
        from types import SimpleNamespace
        from uuid import uuid4
        from app.domain.services import push_service
        from app.domain.services.otp import device_channel

        sent = {"data": [], "seen": []}

        async def tokens_for_users(db, ids):
            return ["tok-android", "tok-iphone"]

        async def token_platforms(db, tokens):
            return {"tok-android": "android", "tok-iphone": "ios"}

        async def data_push(tokens, *, data, timeout=8.0):
            sent["data"].append((list(tokens), dict(data)))
            return {"sent": len(tokens), "failed": 0, "invalid_tokens": []}

        async def seen_push(tokens, *, title, body, data, timeout=8.0, data_only=False):
            sent["seen"].append((list(tokens), title, body, dict(data)))
            return {"sent": len(tokens), "failed": 0, "invalid_tokens": []}

        monkeypatch.setattr(push_service, "tokens_for_users", tokens_for_users)
        monkeypatch.setattr(push_service, "token_platforms", token_platforms)
        monkeypatch.setattr(push_service, "_send_data_push_bounded", data_push)
        monkeypatch.setattr(push_service, "_send_push_bounded", seen_push)

        class _Db:
            async def execute(self, *_a, **_k):
                return SimpleNamespace(scalar_one_or_none=lambda: None)

        ch = SimpleNamespace(id=uuid4(), user_id=uuid4(), purpose="new_device", resend_count=0)
        await device_channel.notify_approval(_Db(), ch)

        assert sent["data"] == [(["tok-android"], {"type": "login_approval", "approval_id": str(ch.id)})]
        (tokens, title, body, data), = sent["seen"]
        assert tokens == ["tok-iphone"] and title and body
        assert data["action_payload"] == f"/security/approvals?id={ch.id}"
        assert not any(part.isdigit() and len(part) == 6 for part in (title + " " + body).split())

    async def test_push_after_commit_waits_for_the_commit(self, env, monkeypatch):
        import asyncio
        from uuid import uuid4
        from app.domain.services import push_service

        calls = []

        async def now(db, ids, **kw):
            calls.append((list(ids), kw["title"]))
            return {"sent": 1, "failed": 0, "invalid_tokens": []}

        monkeypatch.setattr(push_service, "push_to_users_now", now)
        uid = uuid4()
        async with env.factory() as db:
            push_service.push_after_commit(db, [uid], title="rolled back", body="x")
            await db.rollback()
            await asyncio.sleep(0.05)
            assert calls == []
        async with env.factory() as db:
            push_service.push_after_commit(db, [uid], title="committed", body="x")
            await db.commit()
            await asyncio.sleep(0.05)
        assert calls == [([uid], "committed")]
