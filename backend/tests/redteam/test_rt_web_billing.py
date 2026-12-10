"""The website checkout under attack (final audit 07-12).

Race conditions on a real PostgreSQL: the same card payment confirmed by the
browser and delivered by the payment provider many times at the same instant
must open the plan exactly once; a plan paid for a number without an account
is handed over exactly once. Plus broken object-level authorization: one
number's token never reads another number's payment, and an app session token
is not a checkout token. Fake payment provider, synthetic accounts.
"""
from __future__ import annotations

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from uuid import uuid4

import pytest
from sqlalchemy import func, select

from .conftest import API, finding

pytestmark = pytest.mark.asyncio


class _Provider:
    def __init__(self):
        self.intents: dict = {}
        me = self

        class PaymentIntent:
            @staticmethod
            def create(**kw):
                pid = f"pi_rt_{uuid4().hex[:12]}"
                me.intents[pid] = SimpleNamespace(
                    id=pid, client_secret=f"{pid}_secret", status="requires_payment_method",
                    amount=kw["amount"], currency=kw["currency"], metadata=dict(kw["metadata"]),
                    payment_intent=None, customer=None, subscription=None)
                return me.intents[pid]

            @staticmethod
            def retrieve(pid):
                return me.intents[pid]

        self.PaymentIntent = PaymentIntent


@pytest.fixture
def provider(monkeypatch):
    from app.core.config import settings
    from app.domain.services.web_checkout import WebCheckout

    fake = _Provider()

    async def _stripe(self):
        return fake

    async def _enabled(self):
        return True

    monkeypatch.setattr(WebCheckout, "_stripe", _stripe)
    monkeypatch.setattr(WebCheckout, "_enabled", _enabled)
    monkeypatch.setattr(settings, "STRIPE_PUBLISHABLE_KEY", "pk_test_redteam")
    monkeypatch.setattr(settings, "STRIPE_MODE", "test")
    monkeypatch.setattr(settings, "WEB_BILLING_ELEMENTS", True)
    return fake


def _phone() -> str:
    return "+96650" + str(uuid4().int)[:7]


async def _own_number(world, who: str) -> str:
    """The persona proved a number of its own in the app."""
    from app.core.database import async_session_factory
    from app.domain.entities.auth_entities import User
    phone = _phone()
    async with async_session_factory() as db:
        user = await db.get(User, world["ids"]["users"][who])
        user.phone_e164, user.phone_verified_at = phone, datetime.now(timezone.utc)
        await db.commit()
    return phone


async def _token(world, phone: str) -> dict:
    r = await world["http"].post(f"{API}/web-billing/start",
                                 json={"phone": phone, "browser_id": "rt" + uuid4().hex[:18]})
    assert r.status_code == 200, r.text
    assert r.json()["status"] == "signed_in", r.text
    return r.json()


async def _plan(world, key: str) -> dict:
    r = await world["http"].get(f"{API}/web-billing/plans", params={"currency": "usd"})
    assert r.status_code == 200, r.text
    plans = {p["key"]: p for p in r.json()["plans"]}
    if key not in plans:
        pytest.skip("no plans in this database")
    return plans[key]


async def _intent(world, token: str, plan_id: str):
    return await world["http"].post(f"{API}/web-billing/intent", json={"plan_id": plan_id, "currency": "usd"},
                                    headers={"Authorization": f"Bearer {token}"})


async def _deliver(provider, pid: str, n: int):
    """The provider's webhook for one payment, n times at once, each on its
    own connection (as separate workers would)."""
    from app.core.database import async_session_factory
    from app.domain.services.web_checkout import WebCheckout

    async def one(i):
        try:
            async with async_session_factory() as db:
                await WebCheckout(db)._on_payment_intent_succeeded(provider.intents[pid], f"evt_{pid}_{i}")
                await db.commit()
            return "ok"
        except Exception as exc:  # noqa: BLE001 - a loser may be refused, never corrupt
            return type(exc).__name__

    return await asyncio.gather(*(one(i) for i in range(n)))


async def _business_end(world, who: str):
    from app.core.database import async_session_factory
    from app.domain.entities.auth_entities import Organization, User
    from app.domain.services import section_entitlements
    async with async_session_factory() as db:
        user = await db.get(User, world["ids"]["users"][who])
        org = await db.get(Organization, user.organization_id)
        value = section_entitlements.active_subscriptions(org).get("business")
        return section_entitlements.aware(value["end_date"]) if value else None


async def test_one_payment_delivered_many_times_opens_the_plan_once(world, provider):
    from app.core.database import async_session_factory
    from app.domain.entities.payment_entities import StripePayment
    from app.domain.entities.subscription_invoice_entities import SubscriptionInvoice

    phone = await _own_number(world, "customer")
    token = (await _token(world, phone))["token"]
    plan = await _plan(world, "business")
    r = await _intent(world, token, plan["id"])
    assert r.status_code == 200, r.text
    pid = r.json()["payment_intent"]
    provider.intents[pid].status = "succeeded"

    h = {"Authorization": f"Bearer {token}"}
    polls = [world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
             for _ in range(6)]
    results = await asyncio.gather(_deliver(provider, pid, 8), *polls)
    for res in results[1:]:
        if res.status_code >= 500:
            finding("crash", "high", "GET /web-billing/payment (race)", res.text[:200])
    # Whoever lost the race reports the truth on the next look.
    final = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
    assert final.status_code == 200 and final.json()["status"] == "paid", final.text

    end = await _business_end(world, "customer")
    now = datetime.now(timezone.utc)
    async with async_session_factory() as db:
        paid = (await db.execute(select(func.count()).select_from(StripePayment).where(
            StripePayment.stripe_payment_intent_id == pid, StripePayment.status == "paid"))).scalar()
        invoices = (await db.execute(select(func.count()).select_from(SubscriptionInvoice).where(
            SubscriptionInvoice.provider_payment_id == pid))).scalar()
    if end is None or end > now + timedelta(days=400) or invoices != 1 or paid != 1:
        finding("race", "critical", "web-billing activation",
                f"one payment → end={end}, invoices={invoices}, paid rows={paid}")
    assert end is not None and now + timedelta(days=360) < end < now + timedelta(days=400)
    assert invoices == 1 and paid == 1


async def test_a_plan_kept_on_a_number_is_handed_over_once(world, provider):
    from app.core.database import async_session_factory
    from app.domain.entities.auth_entities import User
    from app.domain.entities.payment_entities import StripePayment, WebPrepaidSubscription
    from app.domain.services.web_checkout import claim_for_user

    phone = _phone()
    start = await _token(world, phone)
    assert start["account"] == "none" and start["name"] is None
    plan = await _plan(world, "business")
    r = await _intent(world, start["token"], plan["id"])
    assert r.status_code == 200, r.text
    pid = r.json()["payment_intent"]
    provider.intents[pid].status = "succeeded"
    await _deliver(provider, pid, 8)
    async with async_session_factory() as db:
        rows = (await db.execute(select(WebPrepaidSubscription).where(
            WebPrepaidSubscription.phone_e164 == phone))).scalars().all()
    assert [x.status for x in rows] == ["paid"], [x.status for x in rows]

    # The number's owner arrives: an account that proved this number.
    async with async_session_factory() as db:
        user = await db.get(User, world["ids"]["users"]["expired"])
        user.phone_e164, user.phone_verified_at = phone, datetime.now(timezone.utc)
        await db.commit()

    async def claim():
        async with async_session_factory() as db:
            user = await db.get(User, world["ids"]["users"]["expired"])
            return await claim_for_user(db, user)

    await asyncio.gather(*(claim() for _ in range(8)))
    end = await _business_end(world, "expired")
    now = datetime.now(timezone.utc)
    async with async_session_factory() as db:
        row = (await db.execute(select(WebPrepaidSubscription).where(
            WebPrepaidSubscription.phone_e164 == phone))).scalar_one()
        payments = (await db.execute(select(func.count()).select_from(StripePayment).where(
            StripePayment.stripe_payment_intent_id == pid))).scalar()
    if row.status != "claimed" or payments != 1 or end is None or end > now + timedelta(days=400):
        finding("race", "critical", "web-billing prepaid claim",
                f"status={row.status}, payments={payments}, end={end}")
    assert row.status == "claimed" and str(row.claimed_user_id) == str(world["ids"]["users"]["expired"])
    assert payments == 1
    assert end is not None and now + timedelta(days=360) < end < now + timedelta(days=400)


async def test_tokens_stay_in_their_lane(world, provider):
    a = await _own_number(world, "customer")
    b = await _own_number(world, "rival")
    ta, tb = (await _token(world, a))["token"], (await _token(world, b))["token"]
    plan = await _plan(world, "business")
    r = await _intent(world, ta, plan["id"])
    assert r.status_code == 200, r.text
    pid = r.json()["payment_intent"]

    other = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid},
                                    headers={"Authorization": f"Bearer {tb}"})
    if other.status_code == 200:
        finding("privilege", "critical", "GET /web-billing/payment", "another number's payment is readable")
    assert other.status_code in (403, 404), other.text

    # An app session token is not a checkout token, and nothing is.
    for bad in (world["p"]["customer"].token, "x.y.z", ""):
        res = await world["http"].get(f"{API}/web-billing/me", headers={"Authorization": f"Bearer {bad}"})
        if res.status_code == 200:
            finding("privilege", "critical", "GET /web-billing/me", "accepted a token that is not a checkout token")
        assert res.status_code in (401, 403), res.text
    # A checkout token opens nothing in the app.
    res = await world["http"].get(f"{API}/subscription/status", headers={"Authorization": f"Bearer {ta}"})
    if res.status_code == 200:
        finding("privilege", "critical", "GET /subscription/status", "a checkout token works as an app session")
    assert res.status_code in (401, 403), res.text
    # The recognised number shows no name.
    me = await world["http"].get(f"{API}/web-billing/me", headers={"Authorization": f"Bearer {ta}"})
    assert me.status_code == 200 and me.json().get("name") is None, me.text


async def _pay(world, provider, who: str, key: str, *, consent):
    phone = await _own_number(world, who)
    token = (await _token(world, phone))["token"]
    h = {"Authorization": f"Bearer {token}"}
    plan = await _plan(world, key)
    r = await _intent(world, token, plan["id"])
    assert r.status_code == 200, r.text
    pid = r.json()["payment_intent"]
    provider.intents[pid].status = "succeeded"
    first = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
    assert first.json()["status"] == "paid" and first.json()["renew_ask"] is True, first.text
    assert first.json()["auto_renew"] is None
    if consent is not None:
        # The sheet's «موافق», pressed several times at once.
        answers = await asyncio.gather(*(world["http"].post(
            f"{API}/web-billing/auto-renew", headers=h,
            json={"payment_intent": pid, "consent": consent}) for _ in range(4)))
        assert all(a.status_code == 200 for a in answers), [a.text for a in answers]
    return pid, h


async def test_auto_renew_only_after_consent_and_only_once(world, provider, monkeypatch):
    """The card is bound to renewal only when the payer ticked the box, once
    per payment, whether the page or the provider's webhook arrives first."""
    from app.domain.services.web_checkout import WebCheckout
    calls = []

    async def fake_activate(self, user, org, invoice_no=None, payment_intent_id=None):
        calls.append(payment_intent_id)
        return {"activated": True}

    monkeypatch.setattr(WebCheckout, "activate_auto_renew_after_payment", fake_activate)

    pid, h = await _pay(world, provider, "customer", "business", consent=True)
    from app.core.database import async_session_factory
    polls = [world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
             for _ in range(4)]
    await asyncio.gather(_deliver(provider, pid, 4), *polls)
    async with async_session_factory() as db:
        await WebCheckout(db).apply_auto_renew_for_intent(pid)   # the webhook's own hook
    final = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
    body = final.json()
    assert final.status_code == 200 and body["status"] == "paid", final.text
    assert body["auto_renew"] == "on" and body["renew_ask"] is False
    inv = body["invoice"]
    assert inv and inv["number"] and inv["end"] and inv["amount"] > 0 and inv["plan"]
    if calls.count(pid) != 1:
        finding("race", "high", "web-billing auto-renew", f"activation asked {calls.count(pid)} times")
    assert calls.count(pid) == 1

    # No tick → never bound.
    calls.clear()
    pid2, h2 = await _pay(world, provider, "trusted", "personal", consent=None)
    r = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid2}, headers=h2)
    assert r.json()["status"] == "paid" and r.json()["auto_renew"] is None and r.json()["invoice"]
    assert calls == []
    # Switch turned off, then «موافق»: never bound, and not asked again.
    off = await world["http"].post(f"{API}/web-billing/auto-renew", headers=h2,
                                   json={"payment_intent": pid2, "consent": False})
    assert off.status_code == 200 and off.json()["auto_renew"] is None
    r = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid2}, headers=h2)
    assert r.json()["renew_ask"] is False and r.json()["auto_renew"] is None and calls == []

    # Another number's token cannot tick the box on this payment.
    x = await world["http"].post(f"{API}/web-billing/auto-renew", headers=h2,
                                 json={"payment_intent": pid, "consent": True})
    if x.status_code == 200:
        finding("bola", "high", "POST /web-billing/auto-renew", "consent set on another account's payment")
    assert x.status_code == 404


async def test_a_number_without_an_account_gets_a_receipt_and_no_renewal(world, provider):
    stranger = _phone()
    token = (await _token(world, stranger))["token"]
    h = {"Authorization": f"Bearer {token}"}
    plan = await _plan(world, "personal")
    pid = (await _intent(world, token, plan["id"])).json()["payment_intent"]
    c = await world["http"].post(f"{API}/web-billing/auto-renew", headers=h,
                                 json={"payment_intent": pid, "consent": True})
    assert c.status_code == 409
    provider.intents[pid].status = "succeeded"
    r = await world["http"].get(f"{API}/web-billing/payment", params={"payment_intent": pid}, headers=h)
    body = r.json()
    assert body["status"] == "paid" and body["prepaid"] is True and body["auto_renew"] is None
    assert body["invoice"]["number"].startswith("FW-") and body["invoice"]["start"] is None


async def test_ending_soon_notice_is_sent_once_per_step(world, monkeypatch):
    from app.core.database import async_session_factory
    from app.domain.entities.auth_entities import Organization, User
    from app.domain.entities.notification_entities import AppNotification
    from app.domain.services import push_service, section_entitlements
    from app.workers import subscription_expiry_notices as job

    pushed = []

    async def fake_push(db, *, user_id, title, body, **kw):
        pushed.append((user_id, title))

    monkeypatch.setattr(push_service, "notify_user", fake_push)
    now = datetime.now(timezone.utc)
    end = now + timedelta(days=2, hours=6)
    async with async_session_factory() as db:
        user = await db.get(User, world["ids"]["users"]["rival"])
        org = await db.get(Organization, user.organization_id)
        section_entitlements.activate(org, "business", start=now - timedelta(days=363), end=end)
        org.subscription_end_date = end
        org_id = org.id
        await db.commit()

    assert job.step_for(end, now) == 3
    await job.run_once(now)
    await job.run_once(now)              # the same step again: nothing new
    async with async_session_factory() as db:
        rows = (await db.execute(select(AppNotification).where(
            AppNotification.organization_id == org_id,
            AppNotification.action_payload.like("/subscription?expiring=business-%")))).scalars().all()
    assert rows, "no notice written"
    per_user = {}
    for n in rows:
        per_user[n.user_id] = per_user.get(n.user_id, 0) + 1
    assert set(per_user.values()) == {1}
    assert "خلال 3 أيام" in rows[0].message and "جدّد" in rows[0].message
    # Only this organization's users: the job also serves whatever other
    # organizations share the test database (unit + red-team in one run).
    assert len([p for p in pushed if p[0] in per_user]) == len(rows)
    await job.run_once(now + timedelta(days=1, hours=12))   # next step (1 day)
    async with async_session_factory() as db:
        again = (await db.execute(select(func.count()).select_from(AppNotification).where(
            AppNotification.organization_id == org_id,
            AppNotification.action_payload.like("/subscription?expiring=business-%")))).scalar()
    assert again == 2 * len(rows)
