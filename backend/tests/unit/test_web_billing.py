"""Company-site checkout (erp.fyonacompany.com/pay): phone + code, billing
token that no other API accepts, Stripe Checkout returning to the site."""

from uuid import uuid4

import pytest
from sqlalchemy import select

from app.domain.entities.auth_entities import UserSession
from app.domain.services.payment_service import PaymentService

from tests.unit.auth2_support import (  # noqa: F401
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


async def _start(env, phone=PHONE, channel=None):
    body = {"phone": phone, "browser_id": BROWSER}
    if channel:
        body["channel"] = channel
    return await env.client.post("/web-billing/start", json=body)


async def _signup(env, dev, phone=PHONE):
    """An account made WITHOUT a code: its number is not proved yet, so the
    site still asks for a code (a proved number is recognised at once)."""
    r = await env.client.post("/auth2/register", json={
        "full_name": "مشترك جديد", "phone_e164": phone, "password": "Str0ng-Passw0rd!",
        "device": dev.payload(), **(await proof(env, dev, "register"))})
    assert r.status_code == 200, r.text
    return r.json()


async def _signed_in(env, primary=None):
    primary = primary or DeviceKey(name="Main phone")
    p_auth = await _signup(env, primary)
    r = await _start(env, channel="whatsapp")
    assert r.status_code == 200, r.text
    await drain(env)
    r = await env.client.post("/web-billing/verify", json={
        "challenge_id": r.json()["challenge_id"], "code": env.wa.last_code})
    assert r.status_code == 200, r.text
    return p_auth, primary, r.json()


class TestWebBillingSignIn:
    async def test_main_device_first_then_whatsapp_with_masked_hint(self, env):
        primary = DeviceKey(name="Main phone")
        p_auth = await _signup(env, primary)
        r = await _start(env)
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["channel"] == "device" and body["options"] == ["device", "whatsapp"]
        assert body["primary_device"]["name"] == "Main phone"
        assert "phone_hint" not in body
        h = auth_headers(p_auth, primary)
        pending = (await env.client.get("/auth2/approvals/pending", headers=h)).json()
        assert [p["approval_id"] for p in pending] == [body["challenge_id"]]
        assert pending[0]["device"]["model"] == "Web"
        code = (await env.client.post(f"/auth2/approvals/{body['challenge_id']}/code",
                                      json=await proof(env, primary, "approval_code"),
                                      headers=h)).json()["code"]
        sessions_before = await _sessions(env)
        r = await env.client.post("/web-billing/verify",
                                  json={"challenge_id": body["challenge_id"], "code": code})
        assert r.status_code == 200, r.text
        assert r.json()["token"] and r.json()["expires_in"] == 1800
        # No app session and no device slot for the website.
        assert await _sessions(env) == sessions_before

        r = await env.client.post("/web-billing/resend",
                                  json={"challenge_id": body["challenge_id"], "channel": "whatsapp"})
        assert r.status_code in (404, 409, 410)

    async def test_whatsapp_start_shows_masked_number(self, env):
        await _signup(env, DeviceKey())
        r = await _start(env, channel="whatsapp")
        body = r.json()
        assert body["channel"] == "whatsapp"
        hint = body["phone_hint"]
        digits = "".join(c for c in PHONE if c.isdigit())
        assert hint.startswith("+" + digits[0]) and hint.endswith(digits[-2:])
        assert digits[1:-2] not in hint

    async def test_wrong_code_and_foreign_challenge(self, env):
        await _signup(env, DeviceKey())
        start = (await _start(env, channel="whatsapp")).json()
        await drain(env)
        r = await env.client.post("/web-billing/verify",
                                  json={"challenge_id": start["challenge_id"], "code": "000000"
                                        if env.wa.last_code != "000000" else "111111"})
        assert r.status_code >= 400

    async def test_app_login_challenge_is_not_a_web_challenge(self, env):
        primary = DeviceKey()
        await register(env, primary)
        r = await env.client.post("/auth2/login", json={
            "phone_e164": PHONE, "password": "Strong-pass-123", "device": DeviceKey().payload()})
        vid = r.json().get("verification_id")
        if vid:
            s = await env.client.post("/auth2/login/verify/start",
                                      json={"verification_id": vid, "channel": "whatsapp"})
            await drain(env)
            r = await env.client.post("/web-billing/verify", json={
                "challenge_id": s.json()["challenge_id"], "code": env.wa.last_code})
            assert r.status_code == 404


class TestBillingToken:
    async def test_billing_token_is_not_an_access_token(self, env):
        _, _, signed = await _signed_in(env)
        h = {"Authorization": f"Bearer {signed['token']}"}
        assert (await env.client.get("/auth/me", headers=h)).status_code == 401
        r = await env.client.get("/web-billing/me", headers=h)
        assert r.status_code == 200 and "subscription" in r.json()

    async def test_access_token_is_not_a_billing_token(self, env):
        dev = DeviceKey()
        auth = await register(env, dev)
        r = await env.client.get("/web-billing/me", headers=auth_headers(auth, dev))
        assert r.status_code == 401

    async def test_checkout_returns_to_company_site(self, env, monkeypatch):
        _, _, signed = await _signed_in(env)
        seen = {}

        async def fake_checkout(self, user, org, plan_id, period="yearly", target_currency=None,
                                idempotency_key=None, *, success_url=None, cancel_url=None,
                                ui_mode="hosted", return_url=None, show_email=True):
            seen.update(period=period, currency=target_currency, success=success_url,
                        cancel=cancel_url, user=user.id, ui_mode=ui_mode)
            return {"checkout_url": "https://checkout.stripe.com/c/pay/x", "plan_name": "p",
                    "display_amount": 12.99, "display_currency": "USD"}

        monkeypatch.setattr(PaymentService, "create_checkout_session", fake_checkout)
        h = {"Authorization": f"Bearer {signed['token']}"}
        r = await env.client.post("/web-billing/checkout",
                                  json={"plan_id": str(uuid4()), "currency": "sar"}, headers=h)
        assert r.status_code == 200, r.text
        assert r.json()["checkout_url"].startswith("https://checkout.stripe.com/")
        assert seen["period"] == "yearly" and seen["currency"] == "sar"
        assert seen["success"] == "https://erp.fyonacompany.com/pay/done?session_id={CHECKOUT_SESSION_ID}"
        assert seen["cancel"] == "https://erp.fyonacompany.com/pay?cancelled=1"
        assert seen["ui_mode"] == "hosted" and r.json()["ui_mode"] == "hosted"
        assert "client_secret" not in r.json() and "publishable_key" not in r.json()
        r = await env.client.post("/web-billing/checkout",
                                  json={"plan_id": str(uuid4())}, headers={})
        assert r.status_code == 401

    async def _embedded(self, env, monkeypatch, pk, mode="test", ui="embedded"):
        from app.core.config import settings

        monkeypatch.setattr(settings, "STRIPE_PUBLISHABLE_KEY", pk)
        monkeypatch.setattr(settings, "STRIPE_MODE", mode)
        _, _, signed = await _signed_in(env)
        seen = {}

        async def fake_checkout(self, user, org, plan_id, period="yearly", target_currency=None,
                                idempotency_key=None, *, success_url=None, cancel_url=None,
                                ui_mode="hosted", return_url=None, show_email=True):
            seen.update(ui_mode=ui_mode, return_url=return_url)
            emb = ui_mode == "embedded"
            return {"checkout_url": None if emb else "https://checkout.stripe.com/c/pay/x",
                    "session_id": "cs_test_e1", "ui_mode": ui_mode,
                    "client_secret": "cs_test_e1_secret_abc" if emb else None,
                    "plan_name": "p", "display_amount": 12.99, "display_currency": "USD"}

        monkeypatch.setattr(PaymentService, "create_checkout_session", fake_checkout)
        r = await env.client.post("/web-billing/checkout",
                                  json={"plan_id": str(uuid4()), "currency": "usd", "ui": ui},
                                  headers={"Authorization": f"Bearer {signed['token']}"})
        assert r.status_code == 200, r.text
        return r.json(), seen

    async def test_embedded_checkout_returns_client_secret_and_publishable_key(self, env, monkeypatch):
        body, seen = await self._embedded(env, monkeypatch, "pk_test_abc")
        assert seen == {"ui_mode": "embedded",
                        "return_url": "https://erp.fyonacompany.com/pay/done?session_id={CHECKOUT_SESSION_ID}"}
        assert body["ui_mode"] == "embedded" and body["checkout_url"] is None
        assert body["client_secret"] == "cs_test_e1_secret_abc"
        assert body["publishable_key"] == "pk_test_abc" and body["session_id"] == "cs_test_e1"

    async def test_embedded_without_publishable_key_falls_back_to_hosted(self, env, monkeypatch):
        body, seen = await self._embedded(env, monkeypatch, None)
        assert seen["ui_mode"] == "hosted" and body["ui_mode"] == "hosted"
        assert body["checkout_url"].startswith("https://checkout.stripe.com/")
        assert "client_secret" not in body and "publishable_key" not in body

    @pytest.mark.parametrize("key,mode", [("sk_test_secret", "test"), ("pk_live_x", "test"),
                                          ("rk_live_x", "live")])
    async def test_never_exposes_a_non_publishable_or_wrong_mode_key(self, env, monkeypatch, key, mode):
        body, seen = await self._embedded(env, monkeypatch, key, mode)
        assert seen["ui_mode"] == "hosted" and "publishable_key" not in body
        assert key not in str(body)

    async def test_hosted_is_still_the_default(self, env, monkeypatch):
        body, seen = await self._embedded(env, monkeypatch, "pk_test_abc", ui="hosted")
        assert seen["ui_mode"] == "hosted" and body["checkout_url"]

    async def test_payment_status_only_for_own_session(self, env):
        _, _, signed = await _signed_in(env)
        h = {"Authorization": f"Bearer {signed['token']}"}
        r = await env.client.get("/web-billing/payment", params={"session_id": "cs_live_other"},
                                 headers=h)
        assert r.status_code == 404


async def _sessions(env) -> int:
    async with env.factory() as db:
        return len((await db.execute(select(UserSession))).scalars().all())


class TestCheckoutFastPath:
    """confirm_checkout_session: Stripe's own answer decides; the webhook
    handler does the work (amount check + idempotent activation)."""

    def _service(self, monkeypatch, session):
        from app.domain.services import payment_service as ps

        calls = []

        class FakeStripe:
            class checkout:
                class Session:
                    @staticmethod
                    def retrieve(sid):
                        calls.append(("retrieve", sid))
                        return session

        class Payment:
            status = "pending"
            stripe_checkout_session_id = "cs_test_1"

        class DB:
            async def refresh(self, obj):
                obj.status = "paid"

        svc = ps.PaymentService.__new__(ps.PaymentService)
        svc.db = DB()

        async def _stripe():
            return FakeStripe

        async def _completed(sess, event_id=None):
            calls.append(("completed", sess))

        monkeypatch.setattr(svc, "_stripe", _stripe)
        monkeypatch.setattr(svc, "_on_checkout_completed", _completed)
        return svc, Payment(), calls

    async def test_paid_session_runs_the_webhook_handler(self, monkeypatch):
        sess = type("S", (), {"status": "complete", "payment_status": "paid"})()
        svc, pay, calls = self._service(monkeypatch, sess)
        assert await svc.confirm_checkout_session(pay) == "paid"
        assert calls == [("retrieve", "cs_test_1"), ("completed", sess)]

    async def test_unpaid_or_open_session_does_nothing(self, monkeypatch):
        for st, ps_ in (("open", "unpaid"), ("complete", "unpaid"), ("expired", "unpaid")):
            sess = type("S", (), {"status": st, "payment_status": ps_})()
            svc, pay, calls = self._service(monkeypatch, sess)
            assert await svc.confirm_checkout_session(pay) == "pending"
            assert [c[0] for c in calls] == ["retrieve"]

    async def test_already_paid_is_not_asked_again(self, monkeypatch):
        sess = type("S", (), {"status": "complete", "payment_status": "paid"})()
        svc, pay, calls = self._service(monkeypatch, sess)
        pay.status = "paid"
        assert await svc.confirm_checkout_session(pay) == "paid" and calls == []


class TestCreateCheckoutSessionUiMode:
    """create_checkout_session: embedded sessions differ from hosted ones only
    in how Stripe shows the page (ui_mode + return_url instead of
    success/cancel URLs); line item, metadata and pending row are the same."""

    def _service(self, monkeypatch):
        from app.domain.services import payment_service as ps
        from app.domain.services import section_entitlements

        created = []

        class FakeSession:
            id = "cs_test_ui"
            url = "https://checkout.stripe.com/c/pay/cs_test_ui"
            client_secret = "cs_test_ui_secret_xyz"

        class FakeStripe:
            class checkout:
                class Session:
                    @staticmethod
                    def create(**kw):
                        created.append(kw)
                        return FakeSession()

        class Plan:
            id = uuid4()
            name = "Business"
            name_en = "Business"
            package_type = "business"

        class DB:
            added = []

            def add(self, obj):
                self.added.append(obj)

            async def flush(self):
                pass

            async def commit(self):
                pass

            async def refresh(self, obj):
                pass

        svc = ps.PaymentService.__new__(ps.PaymentService)
        svc.db = DB()

        async def _enabled():
            return True

        async def get_plan(_pid):
            return Plan()

        async def _stripe():
            return FakeStripe

        async def _resolve_charge(plan, period, cur):
            return {"amount_minor": 4999, "currency": "usd", "base_amount": 1.0, "base_currency": "YER",
                    "exchange_rate": 1.0, "source": "test"}

        monkeypatch.setattr(svc, "_enabled", _enabled)
        monkeypatch.setattr(svc, "get_plan", get_plan)
        monkeypatch.setattr(svc, "_stripe", _stripe)
        monkeypatch.setattr(svc, "_resolve_charge", _resolve_charge)
        monkeypatch.setattr(section_entitlements, "validate_purchase", lambda org, key: None)
        user = type("U", (), {"id": uuid4(), "email": "a@example.com"})()
        org = type("O", (), {"id": uuid4()})()
        return svc, user, org, created

    async def test_embedded_session(self, monkeypatch):
        svc, user, org, created = self._service(monkeypatch)
        out = await svc.create_checkout_session(
            user, org, uuid4(), "yearly", "usd", "k1", ui_mode="embedded",
            return_url="https://erp.fyonacompany.com/pay/done?session_id={CHECKOUT_SESSION_ID}")
        kw = created[0]
        assert kw["ui_mode"] == "embedded" and kw["mode"] == "payment"
        assert kw["return_url"].endswith("session_id={CHECKOUT_SESSION_ID}")
        assert "success_url" not in kw and "cancel_url" not in kw
        assert kw["metadata"]["fyona_amount_minor"] == 4999
        assert out["client_secret"] == "cs_test_ui_secret_xyz" and out["ui_mode"] == "embedded"
        assert out["session_id"] == "cs_test_ui"
        assert svc.db.added[-1].stripe_checkout_session_id == "cs_test_ui"
        assert svc.db.added[-1].status == "pending"

    async def test_hosted_session_unchanged(self, monkeypatch):
        svc, user, org, created = self._service(monkeypatch)
        out = await svc.create_checkout_session(
            user, org, uuid4(), "yearly", "usd", "k2",
            success_url="https://s/ok", cancel_url="https://s/no")
        kw = created[0]
        assert "ui_mode" not in kw and "return_url" not in kw
        assert kw["success_url"] == "https://s/ok" and kw["cancel_url"] == "https://s/no"
        assert out["client_secret"] is None and out["checkout_url"].startswith("https://checkout.stripe.com/")

    async def test_embedded_needs_return_url_and_known_mode(self, monkeypatch):
        svc, user, org, created = self._service(monkeypatch)
        with pytest.raises(ValueError):
            await svc.create_checkout_session(user, org, uuid4(), ui_mode="embedded")
        with pytest.raises(ValueError):
            await svc.create_checkout_session(user, org, uuid4(), ui_mode="custom", return_url="https://x")
        assert created == []


def test_visible_push_has_apns_sound_and_wake():
    """iPhone: default sound + content-available (tray-key claim); the
    Android part of the message is untouched."""
    from app.domain.services.push_service import _build_message

    m = _build_message("tok", title="t", body="b", data={"notif_tag": "x"})
    assert m.apns.payload.aps.sound == "sound_1.wav"
    assert m.apns.payload.aps.content_available is True
    assert m.apns.headers == {"apns-collapse-id": "x"}
    assert m.android.notification.channel_id
    m2 = _build_message("tok", title="t", body="b", data={})
    assert m2.apns.headers is None and m2.apns.payload.aps.sound == "sound_1.wav"
