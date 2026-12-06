"""Country OTP providers (owner, 04-12): Saudi = Tawked only (WhatsApp with
our code + Verify SMS), Syria = MsgPlus SMS, Yemen = QuickConnect, the rest
unchanged. Delivery truth: provider answers are recorded as they are."""

import hashlib
import hmac
import json
import time

import httpx
import pytest

from app.api.v1.otp_webhooks import tawked_status, valid_tawked_signature
from app.core import outbound_http
from app.core.config import settings
from app.domain.services.otp import engine, providers, regional
from app.domain.services.otp.engine import OtpError
from app.domain.services.otp.providers import SendResult, SmsRouter, WhatsAppRouter

from tests.unit.auth2_support import FakeProvider, drain, env  # noqa: F401

SA = "+966501234567"
SY = "+963933123456"
YE = "+967771234567"
UK = "+447700900123"


@pytest.fixture()
def keys(monkeypatch):
    monkeypatch.setattr(settings, "TAWKED_API_KEY", "tk_test_x")
    monkeypatch.setattr(settings, "TAWKED_WA_TEMPLATE", "fyona_code")
    monkeypatch.setattr(settings, "MSGPLUS_API_KEY", "mp_test_x")
    monkeypatch.setattr(settings, "SMS_QUICKCONNECT_API_KEY", "qc_test_x")
    monkeypatch.setattr(settings, "SMS_TO_API_KEY", "smsto_test_x")


@pytest.fixture()
def http():
    seen: list[httpx.Request] = []
    box = {"handler": None}

    def handler(request: httpx.Request):
        seen.append(request)
        return box["handler"](request)

    outbound_http.set_transport_for_tests(httpx.MockTransport(handler))
    yield type("Http", (), {"seen": seen, "box": box})
    outbound_http.set_transport_for_tests(None)


class TestRouting:
    def test_each_country_goes_to_its_provider(self, keys):
        """Owner, 04-12: SMS per country, never another provider."""
        r = SmsRouter()
        assert r.route(SA) == (r.saudi, False)   # Tawked only
        assert r.route(SY) == (r.syria, False)   # MsgPlus only
        assert r.route(YE) == (r.local, False)   # Quick Connect only
        assert r.route(UK) == (r.world, False)   # SMS.to international
        w = WhatsAppRouter()
        for number in (SA, SY, YE, UK):         # WhatsApp: SMS.to Verify, all
            assert isinstance(w.for_number(number), regional.SmsToVerifyWhatsApp)

    async def test_saudi_sms_waits_for_tawked_never_a_substitute(self, keys, http,
                                                                 monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        http.box["handler"] = lambda req: httpx.Response(200, json={"message_id": "x"})
        result = await SmsRouter().send_code(to_e164=SA, code="123456", locale="ar")
        assert not result.ok and result.error_code == "saudi_sms_not_configured"
        assert http.seen == []  # no SMS.to, no one else

    def test_routing_table_reports_readiness(self, keys, monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", None)
        t = providers.routing_table()
        assert t["saudi"]["sms"] == "tawked_verify" and t["saudi"]["sms_ready"] is False
        assert t["syria"]["sms_ready"] and t["yemen"]["sms_ready"] and t["world"]["sms_ready"]
        assert all(row["whatsapp"] == "smsto_verify_whatsapp" and not row["whatsapp_ready"]
                   for row in t.values())

    async def test_saudi_failure_never_goes_to_another_provider(self, keys, http):
        http.box["handler"] = lambda req: httpx.Response(
            403, json={"error": {"code": "account_not_active", "message": "x"}})
        result = await SmsRouter().send_code(to_e164=SA, code="123456", locale="ar")
        assert not result.ok and result.error_code == "tawked_account_not_active"
        assert {req.url.host for req in http.seen} == {"tawked.com"}

    async def test_syria_failure_never_goes_to_smsto(self, keys, http):
        """Owner, 04-12: Syria SMS is MsgPlus only (no balance → a real failure)."""
        def handler(req):
            if req.url.host == "sms.msgplus.tech":
                return httpx.Response(402, json={"success": False, "message": "no balance"})
            return httpx.Response(200, json={"success": True, "message_id": "s1"})
        http.box["handler"] = handler
        result = await SmsRouter().send_code(to_e164=SY, code="123456", locale="ar")
        assert not result.ok
        assert [req.url.host for req in http.seen] == ["sms.msgplus.tech"]


class TestSmsToVerify:
    """WhatsApp for every country through the SMS.to Verify API (owner, 04-12)."""

    @pytest.fixture()
    def app(self, keys, monkeypatch):
        monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", "guid-test-1")

    async def test_custom_code_only_when_smsto_allows_it(self, app, http, monkeypatch):
        monkeypatch.setattr(settings, "SMSTO_VERIFY_CUSTOM_CODE", True)
        body = regional.SmsToVerifyWhatsApp.build_payload(SA, "482913", "ar")
        assert body["code"] == "482913"
        assert not regional.SmsToVerifyWhatsApp.makes_own_code()

    async def test_whatsapp_only_smsto_makes_the_code(self, app, http):
        http.box["handler"] = lambda req: httpx.Response(200, json={
            "success": True, "message": "queued", "data": {"trackingId": "trk-1"}})
        result = await regional.SmsToVerifyWhatsApp().send_code(
            to_e164=SA, code="482913", locale="ar")
        assert result.ok and result.message_id == "stv:trk-1"
        req = http.seen[0]
        assert str(req.url) == "https://verifyapi.sms.to/api/v1/verifications/create"
        assert req.headers["authorization"] == "Bearer smsto_test_x"
        body = json.loads(req.content)
        assert body["guid"] == "guid-test-1" and body["recipient"] == SA
        assert "code" not in body, "SMS.to makes the WhatsApp code (custom codes refused)"
        assert [c["channel"] for c in body["channels"]] == ["whatsapp"], \
            "SMS.to must never send its own SMS: the country's provider does"
        assert "message_language" not in body  # Arabic: the app's default template

    async def test_any_refusal_lets_the_country_sms_take_over(self, app, http):
        for status, payload in ((402, {"success": False, "message": "Insufficient balance"}),
                                (422, {"success": False, "message": "Validation failed"}),
                                (401, {"success": False, "message": "Invalid API Key"})):
            http.box["handler"] = lambda req, s=status, p=payload: httpx.Response(s, json=p)
            result = await regional.SmsToVerifyWhatsApp().send_code(
                to_e164=UK, code="1", locale="en")
            assert not result.ok and result.permanent
            assert result.error_code == f"smsto_wa_http_{status}"
            assert providers.sms_fallback_allowed(result.error_code)
        http.box["handler"] = lambda req: httpx.Response(503, json={})
        result = await regional.SmsToVerifyWhatsApp().send_code(to_e164=UK, code="1", locale="en")
        assert not result.ok and not result.permanent  # outage: retried first
        assert providers.sms_fallback_allowed("smsto_wa_not_configured")

    async def test_accepted_is_not_delivered(self, app, http):
        """Delivery truth: only SMS.to's channel status says delivered."""
        def details(channels, status="active", reason=None):
            return httpx.Response(200, json={"success": True, "data": {
                "verification_id": "trk-1", "status": status, "failed_reason": reason,
                "attempted_channels": channels}})
        answers = iter([
            details([]),
            details([{"channel": "whatsapp", "status": "DELIVERED"}]),
            details([{"channel": "whatsapp", "status": "SEEN"}]),
            details([{"channel": "whatsapp", "status": "FAILED"}], "failed", "no_whatsapp"),
            details([], "expired"),
            httpx.Response(404, json={}),
        ])
        http.box["handler"] = lambda req: next(answers)
        p = regional.SmsToVerifyWhatsApp()
        assert await p.fetch_status("stv:trk-1") == ("accepted", None)
        assert await p.fetch_status("stv:trk-1") == ("delivered", None)
        assert await p.fetch_status("stv:trk-1") == ("read", None)
        assert await p.fetch_status("stv:trk-1") == ("failed", "smsto_wa_no_whatsapp")
        assert await p.fetch_status("stv:trk-1") == ("failed", "smsto_wa_expired")
        assert await p.fetch_status("stv:trk-1") is None
        assert str(http.seen[0].url) == "https://verifyapi.sms.to/api/v1/verifications/trk-1"
        assert await p.fetch_status("tkv:other") is None  # not ours: no call
        assert len(http.seen) == 6

    async def test_not_configured_without_the_application(self, keys, monkeypatch):
        monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", None)
        assert not regional.SmsToVerifyWhatsApp().configured()


@pytest.fixture()
def net(env, keys, http, no_meta_receipts, monkeypatch):
    monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", "guid-test-1")
    monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", True)
    state = {"wa": "FAILED"}

    def handler(req):
        host, path = req.url.host, req.url.path
        if host == "verifyapi.sms.to" and path.endswith("/create"):
            return httpx.Response(200, json={"success": True, "data": {"trackingId": "t1"}})
        if host == "verifyapi.sms.to":
            return httpx.Response(200, json={"success": True, "data": {
                "status": "active", "attempted_channels": [
                    {"channel": "whatsapp", "status": state["wa"]}]}})
        if host == "tawked.com":
            return httpx.Response(200, json={"id": "v1", "status": "pending"})
        if host == "sms.msgplus.tech":
            return httpx.Response(200, json={"success": True, "data": {"id": 77}})
        if host == "quickconnect-ye.com" or "quickconnect" in host:
            return httpx.Response(201, json={"success": True, "data": {"id": "q1"}})
        if host == "api.sms.to":
            return httpx.Response(200, json={"success": True, "message_id": "w1"})
        return httpx.Response(404, json={})
    http.box["handler"] = handler
    providers.reset_defaults()
    yield type("Net", (), {"http": http, "state": state})
    providers.reset_defaults()


class TestCountryFlow:
    """Engine + real routers, only the network is fake: WhatsApp (SMS.to)
    fails → the right country's SMS, one code, one paid SMS at most."""

    @pytest.mark.parametrize("phone,sms_host", [
        (SA, "tawked.com"), (SY, "sms.msgplus.tech"), (UK, "api.sms.to")])
    async def test_whatsapp_failed_goes_to_the_country_sms(self, env, net, phone, sms_host):
        cid = await _start(env, phone=phone)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.wa_status == "failed" and ch.sms_sent
        sms_calls = [r for r in net.http.seen if r.url.host != "verifyapi.sms.to"]
        assert [r.url.host for r in sms_calls] == [sms_host], "exactly one SMS, right provider"
        create = json.loads(next(r for r in net.http.seen
                                 if r.url.path.endswith("/create")).content)
        assert "code" not in create  # SMS.to makes the WhatsApp code
        if sms_host != "tawked.com":  # send-only SMS: FYONA's own code
            from app.domain.services.otp.secrets_box import decrypt
            assert decrypt(ch.code_enc) in sms_calls[0].content.decode()

    async def test_yemen_whatsapp_failed_goes_to_quickconnect(self, env, net):
        cid = await _start(env, phone=YE)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.sms_sent
        hosts = [r.url.host for r in net.http.seen if r.url.host != "verifyapi.sms.to"]
        assert len(hosts) == 1 and hosts[0] not in ("api.sms.to", "tawked.com",
                                                    "sms.msgplus.tech")

    async def test_whatsapp_delivered_means_no_paid_sms(self, env, net):
        net.state["wa"] = "DELIVERED"
        cid = await _start(env, phone=UK)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.status == "delivered" and not ch.sms_sent
        assert {r.url.host for r in net.http.seen} == {"verifyapi.sms.to"}

    async def test_saudi_sms_not_approved_yet_sends_nothing_elsewhere(self, env, net,
                                                                     monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        cid = await _start(env, phone=SA)
        await drain(env)
        await _two_wa_deadlines(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        # Owner 05-12: the SMS step is skipped, the cycle goes on on WhatsApp.
        assert not ch.sms_sent and ch.status_reason == "all_steps_failed"
        assert {r.url.host for r in net.http.seen} == {"verifyapi.sms.to"}


def test_smsto_channel_expiry_never_above_60(monkeypatch):
    monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", "guid-test-1")
    monkeypatch.setattr(settings, "AUTH_OTP_TTL_SECONDS", 300)
    p = regional.SmsToVerifyWhatsApp.build_payload(UK, "123456", "ar")
    assert p["channels"][0]["expiry_time"] == 60  # SMS.to: "cannot be greater than 60"


def test_smsto_channel_expiry_follows_the_console_setting(monkeypatch):
    # Once the Verify application's expiry is raised in the SMS.to console,
    # the same number in SMSTO_VERIFY_EXPIRY_SECONDS; never above our TTL.
    monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", "guid-test-1")
    monkeypatch.setattr(settings, "AUTH_OTP_TTL_SECONDS", 300)
    monkeypatch.setattr(settings, "SMSTO_VERIFY_EXPIRY_SECONDS", 300)
    p = regional.SmsToVerifyWhatsApp.build_payload(UK, "123456", "ar")
    assert p["channels"][0]["expiry_time"] == 300
    monkeypatch.setattr(settings, "SMSTO_VERIFY_EXPIRY_SECONDS", 900)
    assert regional.SmsToVerifyWhatsApp.build_payload(UK, "1", "ar")["channels"][0]["expiry_time"] == 300


class TestProviderCodes:
    """Owner 04-12: providers that make and check their own codes (SMS.to
    Verify WhatsApp, Tawked SMS) — FYONA accepts such a code only on the
    provider's explicit success for this challenge's current message."""

    WA_CODE = "735102"
    TK_CODE = "551177"

    @pytest.fixture()
    def codes(self, net):
        inner = net.http.box["handler"]
        box = {"wa_used": False, "wa_expired": False, "down": False, "tk_used": False}

        def handler(req):
            if req.url.host == "verifyapi.sms.to" and req.url.path.endswith("/confirm"):
                if box["down"]:
                    return httpx.Response(503, json={})
                body = json.loads(req.content)
                if box["wa_expired"]:
                    # SMS.to's real answer (06-12), right code or wrong.
                    return httpx.Response(400, json={
                        "success": False, "message": "Verification has expired", "data": [],
                        "errors": {"code": 9140, "message": "Verification has expired"}})
                ok = (body.get("id") == "t1" and body.get("password") == self.WA_CODE
                      and not box["wa_used"])
                box["wa_used"] = box["wa_used"] or ok
                return httpx.Response(200, json={"success": ok,
                                                  "message": "Verified" if ok else "Invalid"})
            if req.url.host == "tawked.com" and req.url.path.endswith("/verify/check"):
                body = json.loads(req.content)
                ok = body.get("code") == self.TK_CODE and not box["tk_used"]
                box["tk_used"] = box["tk_used"] or ok
                return httpx.Response(200, json={"verified": ok,
                                                  "status": "verified" if ok else "invalid_code"})
            return inner(req)
        net.http.box["handler"] = handler
        return box

    @staticmethod
    def _confirms(net):
        return [r for r in net.http.seen if r.url.path.endswith("/confirm")]

    @staticmethod
    async def _verify(env, cid, code):
        async with env.factory() as db:
            try:
                ch, _payload, _phone = await engine.verify(db, cid, code,
                                                           purposes=["password_reset"])
                await db.commit()
                return "ok"
            except OtpError as exc:
                await db.rollback()
                return exc.code

    async def _wa_sent(self, env, phone=UK, state="DELIVERED", net=None):
        if net is not None:
            net.state["wa"] = state
        cid = await _start(env, phone=phone)
        await drain(env)
        return cid

    async def test_whatsapp_code_confirmed_by_smsto(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)
        assert await self._verify(env, cid, self.WA_CODE) == "ok"
        assert (await _ch(env, cid)).status == "verified"

    async def test_never_on_format_or_delivery(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)  # WhatsApp DELIVERED
        assert await self._verify(env, cid, "123456") == "otp_invalid_code"
        assert (await _ch(env, cid)).attempts == 1

    async def test_no_reuse(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)
        assert await self._verify(env, cid, self.WA_CODE) == "ok"
        assert await self._verify(env, cid, self.WA_CODE) == "otp_already_used"

    async def test_concurrent_attempts_one_success(self, env, net, codes):
        import asyncio
        cid = await self._wa_sent(env, net=net)
        results = await asyncio.gather(*[self._verify(env, cid, self.WA_CODE)
                                         for _ in range(4)])
        # SQLite has no row lock here: the provider's single use holds the
        # line; the lock itself is proven on PostgreSQL
        # (test_auth2_postgres::test_provider_code_accepted_once_under_parallel_attempts).
        assert results.count("ok") == 1
        assert (await _ch(env, cid)).status == "verified"

    async def test_guessing_stops_at_max_attempts(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)
        out = [await self._verify(env, cid, f"00000{i}")
               for i in range(settings.AUTH_OTP_MAX_ATTEMPTS)]
        assert out[-1] == "otp_locked"
        asked = len(self._confirms(net))
        assert await self._verify(env, cid, self.WA_CODE) == "otp_locked"
        assert len(self._confirms(net)) == asked, "a locked session asks nobody"

    async def test_expired_at_smsto_or_at_fyona(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)
        codes["wa_expired"] = True  # SMS.to's own window (60 s) is over
        # Owner 06-12: said as «expired, resend», not «wrong code», and the
        # try is not counted against the user.
        assert await self._verify(env, cid, self.WA_CODE) == "otp_provider_expired"
        assert (await _ch(env, cid)).attempts == 0
        codes["wa_expired"] = False
        env.clock.advance(settings.AUTH_OTP_TTL_SECONDS + 1)  # FYONA's session is over
        asked = len(self._confirms(net))
        assert await self._verify(env, cid, self.WA_CODE) == "otp_expired"
        assert len(self._confirms(net)) == asked

    async def test_provider_down_is_not_success(self, env, net, codes):
        cid = await self._wa_sent(env, net=net)
        codes["down"] = True
        assert await self._verify(env, cid, self.WA_CODE) == "otp_invalid_code"
        codes["down"] = False
        assert await self._verify(env, cid, self.WA_CODE) == "ok"

    @pytest.mark.parametrize("which", ["whatsapp", "sms"])
    async def test_whatsapp_late_then_sms_both_codes_work(self, env, net, codes, which):
        # WhatsApp still pending at the deadline → the country's SMS (send-only,
        # FYONA's code). Either code completes the same session, once.
        cid = await self._wa_sent(env, net=net, state="SENT")
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.sms_sent
        from app.domain.services.otp.secrets_box import decrypt
        code = self.WA_CODE if which == "whatsapp" else decrypt(ch.code_enc)
        assert await self._verify(env, cid, code) == "ok"
        other = decrypt(ch.code_enc) if which == "whatsapp" else self.WA_CODE
        assert await self._verify(env, cid, other) == "otp_already_used"

    async def test_failed_whatsapp_is_not_asked(self, env, net, codes):
        cid = await self._wa_sent(env, net=net, state="FAILED")
        await _two_wa_deadlines(env)
        assert await self._verify(env, cid, self.WA_CODE) == "otp_invalid_code"
        assert self._confirms(net) == [], "its code never reached anyone"

    async def test_saudi_tawked_sms_code(self, env, net, codes):
        cid = await self._wa_sent(env, phone=SA, net=net, state="FAILED")
        await _two_wa_deadlines(env)
        assert (await _ch(env, cid)).sms_sent
        assert await self._verify(env, cid, "999999") == "otp_invalid_code"
        assert await self._verify(env, cid, self.TK_CODE) == "ok"

    async def test_number_and_session_bound(self, env, net, codes):
        # A second session (another number) never borrows the first one's code.
        cid1 = await self._wa_sent(env, net=net)
        async with env.factory() as db:
            ch2 = await engine.start(db, purpose="password_reset", phone_e164=SY,
                                     ip="203.0.113.10", device_id="dev-regional-2",
                                     country="SY")
            await db.commit()
            cid2 = ch2.id
        await drain(env)
        # Both got tracking id "t1" from the fake; mark the second's as another one.
        async with env.factory() as db:
            from sqlalchemy import update as _update
            from app.domain.entities.auth2_entities import OtpDelivery
            await db.execute(_update(OtpDelivery).where(OtpDelivery.challenge_id == cid2)
                             .values(provider_message_id="stv:other"))
            await db.commit()
        assert await self._verify(env, cid2, self.WA_CODE) == "otp_invalid_code"
        assert await self._verify(env, cid1, self.WA_CODE) == "ok"


class TestSmsToVerifyWebhook:
    """The SMS.to Verify app callback (owner 04-12): unsigned, so only a hint;
    the status applied is SMS.to's own, read back with our key."""

    @staticmethod
    def _url(token=None):
        from app.api.v1.otp_webhooks import smsto_verify_callback_token
        return f"/webhooks/smsto-verify/{token or smsto_verify_callback_token()}"

    @staticmethod
    def _sms(net):
        # Paid sends only (a provider's status read is a GET).
        return [r for r in net.http.seen
                if r.url.host != "verifyapi.sms.to" and r.method == "POST"]

    async def test_failed_whatsapp_sends_the_country_sms_once(self, env, net):
        cid = await _start(env, phone=SY)
        await drain(env)
        body = {"trackingId": "t1", "status": "FAILED", "channel": "whatsapp"}
        for _ in range(3):  # SMS.to retries: one WhatsApp retry, never three
            r = await env.client.post(self._url(), json=body)
            assert r.status_code == 200
            await drain(env)
        creates = [x for x in net.http.seen if x.url.path.endswith("/create")]
        assert len(creates) == 2 and self._sms(net) == []
        env.clock.advance(engine.WA_EARLY_AT[0] + 1)  # the retry's own read: FAILED
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.wa_status == "failed" and ch.sms_sent
        assert [x.url.host for x in self._sms(net)] == ["sms.msgplus.tech"]
        await _two_wa_deadlines(env)
        assert len(self._sms(net)) == 1, "the deadline adds nothing either"

    async def test_delivered_whatsapp_means_no_sms(self, env, net):
        net.state["wa"] = "DELIVERED"
        cid = await _start(env, phone=UK)
        await drain(env)
        r = await env.client.post(self._url(), json={"data": {"trackingId": "t1"}})
        assert r.status_code == 200 and r.json()["applied"] == 1
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.status == "delivered" and not ch.sms_sent and self._sms(net) == []

    async def test_a_forged_body_changes_nothing(self, env, net):
        # The body says FAILED, SMS.to says still pending: no SMS.
        net.state["wa"] = "PENDING"
        cid = await _start(env, phone=YE)
        await drain(env)
        r = await env.client.post(self._url(), json={"trackingId": "t1", "status": "FAILED"})
        assert r.status_code == 200 and r.json()["applied"] == 0
        await drain(env)
        assert not (await _ch(env, cid)).sms_sent and self._sms(net) == []
        # The body says DELIVERED, SMS.to says FAILED: the user still gets the SMS.
        net.state["wa"] = "FAILED"
        await env.client.post(self._url(), json={"trackingId": "t1", "status": "DELIVERED"})
        await drain(env)
        env.clock.advance(engine.WA_EARLY_AT[0] + 1)  # WhatsApp retry, read FAILED too
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.status != "delivered" and ch.sms_sent and len(self._sms(net)) == 1

    async def test_wrong_token_or_unknown_id_reads_and_sends_nothing(self, env, net):
        cid = await _start(env, phone=UK)
        await drain(env)
        before = len(net.http.seen)
        r = await env.client.post(self._url("x" * 24), json={"trackingId": "t1"})
        assert r.status_code == 404
        for tid in ("other-id", "../../applications", "t1/../x"):
            r = await env.client.post(self._url(), json={"trackingId": tid})
            assert r.status_code == 200 and r.json()["applied"] == 0
        r = await env.client.post(self._url(), content=b"not json",
                                  headers={"content-type": "text/plain"})
        assert r.status_code == 200 and r.json()["applied"] == 0
        assert len(net.http.seen) == before, "SMS.to is not even asked"
        assert not (await _ch(env, cid)).sms_sent


class TestQuickConnectWebhook:
    """Quick Connect status webhook (Yemen SMS): signed with X-QC-Signature."""

    @staticmethod
    def _post(env, body: dict, secret="qc-hook-secret", event=None):
        from app.api.v1.otp_webhooks import valid_qc_signature  # noqa: F401
        raw = json.dumps(body).encode()
        sig = hmac.new(secret.encode(), raw, hashlib.sha256).hexdigest()
        headers = {"X-QC-Signature": sig, "content-type": "application/json"}
        if event:
            headers["X-QC-Event"] = event
        return env.client.post("/webhooks/quickconnect", content=raw, headers=headers)

    async def _yemen_sms(self, env, net):
        inner = net.http.box["handler"]

        def handler(req):  # Quick Connect's real host
            if req.url.host.endswith("supabase.co") and req.url.path.endswith("/messages"):
                return httpx.Response(201, json={"success": True, "data": {"id": "q1"}})
            return inner(req)
        net.http.box["handler"] = handler
        cid = await _start(env, phone=YE)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.sms_sent and ch.sms_message_id == "qc:q1"
        return cid

    async def test_signed_status_is_applied_once(self, env, net, monkeypatch):
        monkeypatch.setattr(settings, "SMS_QUICKCONNECT_WEBHOOK_SECRET", "qc-hook-secret")
        cid = await self._yemen_sms(env, net)
        body = {"event": "message.delivered", "data": {"id": "q1", "status": "delivered"}}
        for _ in range(2):
            r = await self._post(env, body)
            assert r.status_code == 200 and r.json()["applied"] == 1
        ch = await _ch(env, cid)
        assert ch.sms_status == "delivered"
        posts = [x for x in net.http.seen if x.method == "POST"
                 and x.url.host != "verifyapi.sms.to"]
        assert len(posts) == 1, "a receipt never sends anything"

    async def test_failed_status_is_recorded(self, env, net, monkeypatch):
        monkeypatch.setattr(settings, "SMS_QUICKCONNECT_WEBHOOK_SECRET", "qc-hook-secret")
        cid = await self._yemen_sms(env, net)
        r = await self._post(env, {"data": {"message_id": "q1", "status": "failed",
                                            "error": "undeliverable"}},
                             event="message.failed")
        assert r.status_code == 200
        ch = await _ch(env, cid)
        # The SMS step failed: the cycle's last WhatsApp step is next.
        assert ch.sms_status == "failed" and ch.status == "queued"
        await drain(env)
        assert (await _ch(env, cid)).channel == "whatsapp"

    async def test_unsigned_or_unconfigured_is_refused(self, env, net, monkeypatch):
        body = {"event": "message.delivered", "data": {"id": "q1"}}
        monkeypatch.setattr(settings, "SMS_QUICKCONNECT_WEBHOOK_SECRET", None)
        assert (await self._post(env, body)).status_code == 401
        monkeypatch.setattr(settings, "SMS_QUICKCONNECT_WEBHOOK_SECRET", "qc-hook-secret")
        assert (await self._post(env, body, secret="wrong")).status_code == 401
        r = await self._post(env, {"event": "message.delivered", "data": {"id": "nope"}})
        assert r.status_code == 200 and r.json()["applied"] == 0


class TestTawked:
    async def test_whatsapp_sends_our_code_in_the_template(self, keys, http):
        http.box["handler"] = lambda req: httpx.Response(
            202, json={"id": "wa_1", "status": "accepted"})
        result = await regional.TawkedWhatsAppProvider().send_code(
            to_e164=SA, code="482913", locale="ar")
        assert result.ok and result.message_id == "wa_1"
        req = http.seen[0]
        assert str(req.url) == "https://tawked.com/v1/whatsapp/messages"
        assert req.headers["authorization"] == "Bearer tk_test_x"
        assert json.loads(req.content) == {"to": SA, "template": "fyona_code", "lang": "ar",
                                           "params": {"code": "482913"}}

    async def test_whatsapp_errors_are_real_and_allow_sms(self, keys, http):
        http.box["handler"] = lambda req: httpx.Response(
            409, json={"error": {"code": "no_whatsapp_number", "message": "x"}})
        result = await regional.TawkedWhatsAppProvider().send_code(
            to_e164=SA, code="1", locale="en")
        assert not result.ok and result.permanent
        assert result.error_code == "tawked_no_whatsapp_number"
        assert providers.sms_fallback_allowed(result.error_code)
        assert providers.sms_fallback_allowed("tawked_not_configured")

    async def test_whatsapp_status_read(self, keys, http):
        answers = iter([
            httpx.Response(200, json={"id": "wa_1", "status": "delivered"}),
            httpx.Response(200, json={"id": "wa_1", "status": "failed",
                                      "error": {"code": 131026, "message": "x"}}),
            httpx.Response(404, json={}),
        ])
        http.box["handler"] = lambda req: next(answers)
        p = regional.TawkedWhatsAppProvider()
        assert await p.fetch_status("wa_1") == ("delivered", None)
        assert await p.fetch_status("wa_1") == ("failed", "tawked_131026")
        assert await p.fetch_status("wa_1") is None
        assert str(http.seen[0].url) == "https://tawked.com/v1/whatsapp/messages/wa_1"

    async def test_verify_sms_and_code_check(self, keys, http):
        def handler(req):
            body = json.loads(req.content)
            if req.url.path.endswith("/verify/start"):
                assert body == {"to": SA, "channel": "sms", "lang": "ar", "autofill": "none"}
                return httpx.Response(201, json={"id": "ver_9", "status": "pending"})
            assert body["id"] == "ver_9"
            ok = body["code"] == "7314"
            return httpx.Response(200, json={"id": "ver_9",
                                             "status": "verified" if ok else "pending"})
        http.box["handler"] = handler
        r = SmsRouter()
        sent = await r.send_code(to_e164=SA, code="123456", locale="ar")
        assert sent.ok and sent.message_id == "tkv:ver_9"
        assert await r.check_external(sent.message_id, "7314") is True
        assert await r.check_external(sent.message_id, "0000") is False
        assert await r.check_external("mp:1", "7314") is None
        # No handset receipt from Tawked: its status is read only to learn of
        # a failed send, and «pending» is recorded as «sent», never «delivered».
        assert r.polls(sent.message_id) and not r.reports_delivery(sent.message_id)


class TestMsgPlus:
    async def test_send_uses_template_sender_and_timestamp(self, keys, http):
        http.box["handler"] = lambda req: httpx.Response(
            202, json={"success": True, "sms_log_id": 77, "queued": 1})
        before = int(time.time())
        result = await regional.MsgPlusProvider().send_code(to_e164=SY, code="551177",
                                                            locale="ar")
        assert result.ok and result.message_id == "mp:77"
        req = http.seen[0]
        assert str(req.url) == "https://sms.msgplus.tech/api/v1/send"
        assert req.headers["authorization"] == "Bearer mp_test_x"
        assert abs(int(req.headers["x-timestamp"]) - before) <= 2
        assert json.loads(req.content) == {"sender_id": 190, "template_id": 1,
                                           "numbers": ["963933123456"],
                                           "vars": {"P1": "551177"}}

    async def test_status_is_reported_as_msgplus_says(self, keys, http):
        answers = iter([
            {"status": "processing", "success_count": 0, "failed_count": 0},
            {"status": "done", "success_count": 1, "failed_count": 0},
            {"status": "done", "success_count": 0, "failed_count": 1},
        ])
        http.box["handler"] = lambda req: httpx.Response(200, json=next(answers))
        p = regional.MsgPlusProvider()
        assert await p.fetch_status("mp:77") is None          # still pending
        assert await p.fetch_status("mp:77") == ("sent", None)  # not «delivered»
        assert await p.fetch_status("mp:77") == ("failed", "msgplus_failed")
        assert str(http.seen[0].url) == "https://sms.msgplus.tech/api/v1/sms/77/status"


# ── Engine: the real fallback / truth rules with these providers ──
class PollingWhatsApp(FakeProvider):
    def __init__(self):
        super().__init__("whatsapp", "tawked_whatsapp")
        self.status = ("accepted", None)

    async def fetch_status(self, message_id):
        return self.status


class SaudiSms(FakeProvider):
    """Tawked Verify double: its own code, checked by the provider."""

    def __init__(self):
        super().__init__("sms", "tawked_verify")
        self.provider_code = "7314"
        self.checked: list = []
        self.poll_answer = None

    async def send_code(self, **kw):
        await super().send_code(**kw)
        return SendResult(ok=True, message_id="tkv:ver_1")

    async def check_external(self, message_id, code):
        self.checked.append((message_id, code))
        return message_id == "tkv:ver_1" and code == self.provider_code

    def polls(self, message_id):
        return False


class PolledSms(FakeProvider):
    def __init__(self):
        super().__init__("sms", "msgplus")
        self.answer = None

    async def send_code(self, **kw):
        await super().send_code(**kw)
        return SendResult(ok=True, message_id="mp:5")

    def polls(self, message_id):
        return (message_id or "").startswith("mp:")

    reads = 0

    async def fetch_status(self, message_id):
        self.reads += 1
        return self.answer


async def _start(env, phone=SA, purpose="password_reset"):
    async with env.factory() as db:
        ch = await engine.start(db, purpose=purpose, phone_e164=phone, ip="203.0.113.9",
                                device_id="dev-regional-1", country="SA")
        await db.commit()
        return ch.id


async def _two_wa_deadlines(env):
    """Owner 05-12: WhatsApp, then a WhatsApp retry, each up to its deadline,
    before the country's SMS."""
    for _ in range(2):
        env.clock.advance(settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS + 1)
        await drain(env)


async def _ch(env, cid):
    async with env.factory() as db:
        return await engine.get(db, cid)


@pytest.fixture()
def no_meta_receipts(monkeypatch):
    # Meta's webhook proof is absent on production (blocked account): the
    # Tawked status read must work without it.
    monkeypatch.setattr(settings, "META_WEBHOOK_APP_SECRET", None)


class TestEngine:
    async def test_whatsapp_failed_at_the_provider_sends_sms_at_once(self, env,
                                                                     no_meta_receipts):
        wa = PollingWhatsApp()
        providers.register(wa)
        cid = await _start(env)
        await drain(env)
        assert (await _ch(env, cid)).status == "sent"
        wa.status = ("failed", "tawked_131026")
        env.clock.advance(settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS + 1)
        await drain(env)
        assert len(wa.sent) == 2 and env.sms.sent == []  # WhatsApp retry first
        env.clock.advance(engine.WA_EARLY_AT[0] + 1)
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.wa_status == "failed" and ch.sms_sent and len(env.sms.sent) == 1
        assert ch.status == "fallback_sms" and ch.sms_status == "accepted"

    async def test_whatsapp_delivered_at_the_provider_sends_no_sms(self, env, no_meta_receipts):
        wa = PollingWhatsApp()
        providers.register(wa)
        cid = await _start(env)
        await drain(env)
        wa.status = ("delivered", None)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.status == "delivered" and not ch.sms_sent and env.sms.sent == []

    async def test_not_delivered_by_the_deadline_goes_to_sms(self, env, no_meta_receipts):
        wa = PollingWhatsApp()
        providers.register(wa)
        cid = await _start(env)
        await drain(env)
        wa.status = ("sent", None)  # reached WhatsApp, not the phone
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.wa_status == "sent" and ch.sms_sent and len(env.sms.sent) == 1

    async def test_saudi_without_whatsapp_set_up_gets_the_sms(self, env, keys,
                                                              no_meta_receipts, monkeypatch):
        monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", None)
        providers.register(WhatsAppRouter())  # SMS.to Verify app not made yet
        cid = await _start(env)
        await drain(env)
        ch = await _ch(env, cid)
        assert env.wa.sent == []
        assert ch.wa_error_code == "smsto_wa_not_configured"
        assert ch.sms_sent and len(env.sms.sent) == 1

    async def test_the_tawked_code_and_our_code_are_both_accepted(self, env,
                                                                  no_meta_receipts):
        sms = SaudiSms()
        providers.register(sms)
        env.wa.results = [SendResult(ok=False, error_code="tawked_no_whatsapp_number",
                                     permanent=True)] * 2
        cid = await _start(env)
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.sms_message_id == "tkv:ver_1"
        async with env.factory() as db:
            with pytest.raises(OtpError) as wrong:
                await engine.verify(db, cid, "0000", purposes={"password_reset"})
        assert wrong.value.code == "otp_invalid_code"
        assert (await _ch(env, cid)).attempts == 1
        async with env.factory() as db:
            ch, _payload, phone = await engine.verify(db, cid, "7314",
                                                      purposes={"password_reset"})
            await db.commit()
        assert ch.status == "verified" and phone == SA
        assert sms.checked == [("tkv:ver_1", "0000"), ("tkv:ver_1", "7314")]

    async def test_no_external_check_before_any_sms(self, env, no_meta_receipts):
        sms = SaudiSms()
        providers.register(sms)
        cid = await _start(env)
        await drain(env)
        async with env.factory() as db:
            with pytest.raises(OtpError):
                await engine.verify(db, cid, "7314", purposes={"password_reset"})
        assert sms.checked == []

    @pytest.mark.parametrize("answer,status,sms_status,result", [
        (("failed", "msgplus_failed"), "sent", "failed", "failed"),   # → next WhatsApp step
        (("sent", None), "fallback_sms", "sent", None),               # waits for its deadline
        (("delivered", None), "delivered", "delivered", "delivered"),
    ])
    async def test_polled_sms_status_is_the_truth(self, env, no_meta_receipts,
                                                  answer, status, sms_status, result):
        from app.domain.entities.auth2_entities import OtpDelivery
        sms = PolledSms()
        providers.register(sms)
        env.wa.results = [SendResult(ok=False, error_code="131026", permanent=True)] * 2
        cid = await _start(env, phone=SY)
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.sms_message_id == "mp:5" and ch.next_action_at is not None
        sms_row = ch.current_delivery_id
        env.clock.advance(engine.SMS_POLL_SECONDS + 1)
        await drain(env)
        assert (await _ch(env, cid)).sms_status == "accepted"  # still pending
        sms.answer = answer
        env.clock.advance(engine.SMS_POLL_AT[1] - engine.SMS_POLL_AT[0])  # next read (backoff)
        await drain(env)
        ch = await _ch(env, cid)
        assert (ch.status, ch.sms_status) == (status, sms_status)
        async with env.factory() as db:
            assert (await db.get(OtpDelivery, sms_row)).result == result
        assert len(sms.sent) == 1

    async def test_polling_stops_at_the_sms_deadline(self, env, no_meta_receipts):
        sms = PolledSms()
        providers.register(sms)
        env.wa.results = [SendResult(ok=False, error_code="131026", permanent=True)] * 3
        cid = await _start(env, phone=SY)
        await drain(env)
        sms_row = (await _ch(env, cid)).current_delivery_id
        for _ in range(10):
            env.clock.advance(engine.SMS_POLL_SECONDS + 1)
            await drain(env)
        ch = await _ch(env, cid)
        assert ch.sms_status == "accepted" and ch.next_action_at is None
        # Backoff: a handful of reads per message (10 s, 30 s, deadline), never one per tick.
        assert sms.reads == len(engine.SMS_POLL_AT) + 1
        async with env.factory() as db:
            from app.domain.entities.auth2_entities import OtpDelivery
            d = await db.get(OtpDelivery, sms_row)
        assert d.status == "accepted", "an unanswered follow-up is never «delivered»"
        assert d.result == "sent_no_receipt"
        assert (ch.status, ch.status_reason) == ("failed", "all_steps_failed")


def _tk_sig(raw: bytes, ts: str, secret="tk-hook-secret") -> str:
    return hmac.new(secret.encode(), f"{ts}.".encode() + raw, hashlib.sha256).hexdigest()


class TestTawkedWebhook:
    def test_signature_and_replay(self):
        raw = b'{"event":"message.delivered"}'
        now = int(time.time() * 1000)
        ts = str(now)
        assert valid_tawked_signature(raw, ts, _tk_sig(raw, ts), "tk-hook-secret", now)
        assert not valid_tawked_signature(raw, ts, _tk_sig(raw, ts, "other"),
                                          "tk-hook-secret", now)
        assert not valid_tawked_signature(raw + b" ", ts, _tk_sig(raw, ts),
                                          "tk-hook-secret", now)
        old = str(now - 10 * 60 * 1000)
        assert not valid_tawked_signature(raw, old, _tk_sig(raw, old), "tk-hook-secret", now)
        assert not valid_tawked_signature(raw, ts, _tk_sig(raw, ts), None, now)

    def test_event_parsing(self):
        assert tawked_status("message.failed", {"data": {
            "id": "wa_1", "status": "failed", "error": {"code": 131026}}}) == (
            "wa_1", "failed", "tawked_131026")
        assert tawked_status(None, {"event": "message.read", "data": {"id": "wa_2"}}) == (
            "wa_2", "read", None)
        assert tawked_status("verification.verified", {"data": {"id": "v"}}) is None
        assert tawked_status("message.delivered", {"data": {}}) is None

    async def test_signed_receipt_is_applied_once(self, env, monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_WEBHOOK_SECRET", "tk-hook-secret")
        cid = await _start(env)
        await drain(env)
        mid = (await _ch(env, cid)).wa_message_id
        raw = json.dumps({"event": "message.delivered",
                          "data": {"id": mid, "status": "delivered"}}).encode()
        ts = str(int(time.time() * 1000))
        headers = {"tawked-timestamp": ts, "tawked-signature": _tk_sig(raw, ts),
                   "tawked-event": "message.delivered", "content-type": "application/json"}
        r = await env.client.post("/webhooks/tawked", content=raw, headers=headers)
        assert r.status_code == 200 and r.json()["applied"] == 1
        assert (await _ch(env, cid)).status == "delivered"
        bad = dict(headers, **{"tawked-signature": "0" * 64})
        r = await env.client.post("/webhooks/tawked", content=raw, headers=bad)
        assert r.status_code == 401


class TestDeliveryFollowUp:
    """Owner 04-12: each provider's real status, read with backoff; never
    «delivered» without the provider saying so."""

    async def test_status_reads_per_provider(self, keys, http, monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", True)
        answers = {
            "aalcgjgocszngpcqzjih.supabase.co": {"success": True, "message": {
                "id": "q1", "status": "sent", "delivered_at": None}},
            "tawked.com": {"id": "v1", "status": "pending"},
            "api.sms.to": {"id": "m1", "status": "DELIVERED"},
        }
        http.box["handler"] = lambda req: httpx.Response(200, json=answers[req.url.host])
        r = SmsRouter()
        assert await r.fetch_status("qc:q1") == ("sent", None)
        assert await r.fetch_status("tkv:v1") == ("sent", None)
        assert await r.fetch_status("sto:m1") == ("delivered", None)
        answers["aalcgjgocszngpcqzjih.supabase.co"]["message"]["status"] = "failed"
        answers["tawked.com"]["status"] = "failed"
        answers["api.sms.to"] = {"status": "REJECTED", "failed_reason": "blocked"}
        assert await r.fetch_status("qc:q1") == ("failed", "qc_failed")
        assert await r.fetch_status("tkv:v1") == ("failed", "tawked_send_failed")
        assert await r.fetch_status("sto:m1") == ("failed", "smsto_blocked")
        assert await r.fetch_status("unknown-id") is None
        paths = {(x.url.host, x.url.path) for x in http.seen}
        assert ("tawked.com", "/v1/verify/v1") in paths
        assert ("api.sms.to", "/message/m1") in paths
        assert all(x.method == "GET" for x in http.seen), "a status read never sends"

    async def test_smsto_sent_then_delivered_later(self, env, net):
        # SMS.to (world) can still report DELIVERED after SENT: follow-up goes on.
        state = {"sms": "SENT"}
        inner = net.http.box["handler"]

        def handler(req):
            if req.url.host == "api.sms.to" and req.method == "GET":
                return httpx.Response(200, json={"status": state["sms"]})
            return inner(req)
        net.http.box["handler"] = handler
        cid = await _start(env, phone=UK)
        await drain(env)
        await _two_wa_deadlines(env)
        env.clock.advance(engine.SMS_POLL_AT[0] + 1)
        await drain(env)
        assert (await _ch(env, cid)).sms_status == "sent"
        state["sms"] = "DELIVERED"
        env.clock.advance(engine.SMS_POLL_AT[1])
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.sms_status == "delivered" and ch.next_action_at is None
        sends = [x for x in net.http.seen if x.method == "POST" and x.url.host == "api.sms.to"]
        assert len(sends) == 1

    async def test_yemen_ends_at_sent_and_stops(self, env, net):
        inner = net.http.box["handler"]
        reads = []

        def handler(req):
            if req.url.host.endswith("supabase.co"):
                if req.method == "GET":
                    reads.append(req)
                    return httpx.Response(200, json={"message": {"status": "sent"}})
                return httpx.Response(201, json={"success": True, "data": {"id": "q1"}})
            return inner(req)
        net.http.box["handler"] = handler
        cid = await _start(env, phone=YE)
        await drain(env)
        await _two_wa_deadlines(env)
        for _ in range(30):
            env.clock.advance(10)
            await drain(env)
        ch = await _ch(env, cid)
        assert ch.sms_status == "sent" and ch.status != "delivered"
        # «sent» is never taken as delivered: read on the schedule up to the
        # 60 s deadline, then the cycle's last WhatsApp step.
        assert len(reads) == len(engine.SMS_POLL_AT) + 1
        qc_posts = [x for x in net.http.seen
                    if x.method == "POST" and x.url.host.endswith("supabase.co")]
        assert len(qc_posts) == 1

    async def test_follow_up_stops_once_verified(self, env, net):
        from app.domain.services.otp.secrets_box import decrypt
        cid = await _start(env, phone=SY)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        async with env.factory() as db:
            await engine.verify(db, cid, decrypt(ch.code_enc), purposes=["password_reset"])
            await db.commit()
        before = len(net.http.seen)
        for _ in range(20):
            env.clock.advance(10)
            await drain(env)
        assert len(net.http.seen) == before, "nothing is read for a verified code"

    async def test_late_whatsapp_failure_after_verification_sends_nothing(self, env, net):
        # The user verified (in-app/SMS code) and SMS.to's FAILED callback
        # arrives late: no SMS, the session stays verified.
        from app.api.v1.otp_webhooks import smsto_verify_callback_token
        from app.domain.services.otp.secrets_box import decrypt
        net.state["wa"] = "PENDING"
        cid = await _start(env, phone=UK)
        await drain(env)
        ch = await _ch(env, cid)
        async with env.factory() as db:
            await engine.verify(db, cid, decrypt(ch.code_enc), purposes=["password_reset"])
            await db.commit()
        net.state["wa"] = "FAILED"
        for _ in range(2):  # twice, as SMS.to retries
            r = await env.client.post(f"/webhooks/smsto-verify/{smsto_verify_callback_token()}",
                                      json={"trackingId": "t1", "status": "FAILED"})
            assert r.status_code == 200
            await drain(env)
        ch = await _ch(env, cid)
        assert ch.status == "verified" and not ch.sms_sent
        assert not [x for x in net.http.seen if x.method == "POST"
                    and x.url.host != "verifyapi.sms.to"]

    async def test_provider_outage_on_send_never_uses_another_provider(self, env, net):
        inner = net.http.box["handler"]

        def handler(req):
            if req.url.host == "sms.msgplus.tech":
                return httpx.Response(503, json={})
            return inner(req)
        net.http.box["handler"] = handler
        cid = await _start(env, phone=SY)
        await drain(env)
        await _two_wa_deadlines(env)
        ch = await _ch(env, cid)
        assert ch.sms_status == "failed" and ch.channel == "whatsapp"  # last WA step
        hosts = {x.url.host for x in net.http.seen if x.method == "POST"}
        assert hosts <= {"verifyapi.sms.to", "sms.msgplus.tech"}


class TestEarlyWhatsAppFailure:
    """Live 04-12 (Saudi number): SMS.to marked the WhatsApp FAILED within
    ~20 s and never called back; the SMS must not wait the full 40 s."""

    async def test_failed_whatsapp_falls_back_before_the_deadline(self, env, net):
        net.state["wa"] = "PENDING"
        cid = await _start(env, phone=UK)
        await drain(env)
        env.clock.advance(engine.WA_EARLY_AT[0] + 1)
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.status == "sent" and not ch.sms_sent  # still waiting, no SMS
        net.state["wa"] = "FAILED"
        env.clock.advance(engine.WA_EARLY_AT[1] - engine.WA_EARLY_AT[0])
        await drain(env)
        creates = [x for x in net.http.seen if x.url.path.endswith("/create")]
        assert len(creates) == 2, "the WhatsApp retry started at the 25 s read"
        # Switched at the 25 s read, well before the 40 s deadline.
        assert engine.WA_EARLY_AT[1] < settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS

    async def test_delivered_whatsapp_early_sends_no_sms(self, env, net):
        net.state["wa"] = "DELIVERED"
        cid = await _start(env, phone=UK)
        await drain(env)
        for _ in range(8):
            env.clock.advance(10)
            await drain(env)
        ch = await _ch(env, cid)
        assert ch.wa_status == "delivered" and not ch.sms_sent and ch.next_action_at is None
