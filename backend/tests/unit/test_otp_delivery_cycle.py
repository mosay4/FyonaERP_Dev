"""OTP delivery cycle (owner, 05-12): WhatsApp → WhatsApp → country SMS
(→ WhatsApp), one step at a time, one row per step, one code per cycle.

Mocked providers / mocked network only: nothing ever leaves the process."""

import asyncio
import json

import httpx
import pytest
from sqlalchemy import select

from app.core import outbound_http
from app.core.config import settings
from app.domain.entities.auth2_entities import OtpChallenge, OtpDelivery, OtpEvent
from app.domain.services.otp import engine, providers
from app.domain.services.otp.engine import OtpError
from app.domain.services.otp.providers import SendResult, SmsRouter, WhatsAppRouter
from app.domain.services.otp.secrets_box import decrypt

from tests.unit.auth2_support import FakeProvider, drain, env  # noqa: F401

SA = "+966501234567"
SY = "+963933123456"
YE = "+967771234567"
UK = "+447700900123"
WA_DEADLINE = settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS


class StatusWA(FakeProvider):
    """WhatsApp double whose per-message status can be read (SMS.to Verify)."""

    def __init__(self):
        super().__init__("whatsapp", "smsto_verify_whatsapp")
        self.status: dict = {}
        self.default = ("accepted", None)
        self.reads: list = []

    async def fetch_status(self, message_id):
        self.reads.append(message_id)
        return self.status.get(message_id, self.default)


@pytest.fixture()
def wa(env):
    p = StatusWA()
    providers.register(p)
    return p


@pytest.fixture()
def alerts(monkeypatch):
    seen: list = []
    monkeypatch.setattr(engine, "alert_hook", lambda title, detail: seen.append((title, detail)))
    monkeypatch.setattr(engine, "_alerted", {})
    return seen


async def _start(env, purpose="signup", phone=SA, channel="whatsapp", **kw):
    async with env.factory() as db:
        ch = await engine.start(db, purpose=purpose, phone_e164=phone, channel=channel,
                                ip=kw.pop("ip", "203.0.113.5"),
                                device_id=kw.pop("device_id", "dev-cycle-000001"),
                                country=kw.pop("country", "SA"), **kw)
        await db.commit()
        return ch.id


async def _ch(env, cid) -> OtpChallenge:
    async with env.factory() as db:
        return await engine.get(db, cid)


async def _rows(env, cid) -> list:
    async with env.factory() as db:
        return list((await db.execute(select(OtpDelivery).where(
            OtpDelivery.challenge_id == cid, OtpDelivery.channel.in_(("whatsapp", "sms")))
            .order_by(OtpDelivery.step))).scalars().all())


async def _events(env, cid, kind) -> list:
    async with env.factory() as db:
        return list((await db.execute(select(OtpEvent).where(
            OtpEvent.challenge_id == cid, OtpEvent.kind == kind))).scalars().all())


async def _tick(env, seconds, step=1.0):
    """Advance the clock second by second, running the worker each time."""
    t = 0.0
    while t < seconds:
        env.clock.advance(step)
        t += step
        await drain(env, 1)


def _sends(rows):
    return [r for r in rows if r.status != "skipped"]


def _assert_sequential(rows):
    """Never two sends in flight: each step started after the previous one
    had its outcome (and the DB numbering is gap-free and unique)."""
    assert [r.step for r in rows] == sorted({r.step for r in rows})
    for prev, nxt in zip(rows, rows[1:]):
        assert prev.result is not None, f"step {prev.step} unfinished when {nxt.step} began"
        finished = engine._aw(prev.created_at).timestamp() * 1000 + (prev.latency_ms or 0)
        assert finished <= engine._aw(nxt.created_at).timestamp() * 1000 + 1


async def _verify(env, cid, code, purposes=("signup",)):
    async with env.factory() as db:
        try:
            await engine.verify(db, cid, code, purposes=set(purposes))
            await db.commit()
            return "ok"
        except OtpError as exc:
            await db.rollback()
            return exc.code


class TestWhatsAppFirst:
    async def test_whatsapp_delivered_means_no_sms(self, env, wa):
        wa.default = ("delivered", None)
        cid = await _start(env)
        await drain(env)
        await _tick(env, 200)
        ch = await _ch(env, cid)
        assert ch.status == "delivered" and ch.next_action_at is None
        assert len(wa.sent) == 1 and env.sms.sent == []
        rows = await _rows(env, cid)
        assert [(r.channel, r.step, r.cycle_step, r.result) for r in rows] == [
            ("whatsapp", 1, 1, "delivered")]
        assert rows[0].latency_ms == engine.WA_EARLY_AT[0] * 1000

    async def test_whatsapp_fails_then_retry_delivers_same_code(self, env, wa):
        wa.results = [SendResult(ok=False, error_code="131026", permanent=True)]
        cid = await _start(env)
        await drain(env)
        rows = await _rows(env, cid)
        assert [(r.channel, r.result) for r in rows] == [("whatsapp", "failed"),
                                                         ("whatsapp", None)]
        assert len(wa.sent) == 2 and wa.sent[0]["code"] == wa.sent[1]["code"]
        wa.status[rows[1].provider_message_id] = ("read", None)
        await _tick(env, 120)
        ch = await _ch(env, cid)
        assert ch.status == "read" and env.sms.sent == [] and len(wa.sent) == 2

    async def test_no_receipt_in_40s_retry_then_sms(self, env, wa):
        cid = await _start(env)
        await drain(env)
        await _tick(env, WA_DEADLINE)
        rows = await _rows(env, cid)
        assert [(r.channel, r.result) for r in rows] == [("whatsapp", "sent_no_receipt"),
                                                         ("whatsapp", None)]
        assert env.sms.sent == []
        await _tick(env, WA_DEADLINE)
        rows = await _rows(env, cid)
        assert [(r.channel, r.result) for r in rows] == [
            ("whatsapp", "sent_no_receipt"), ("whatsapp", "sent_no_receipt"), ("sms", None)]
        assert len(env.sms.sent) == 1
        assert env.sms.sent[0]["code"] == wa.sent[0]["code"] == wa.sent[1]["code"]
        # The status was read at the deadline (no webhook proof needed).
        assert len(wa.reads) == 2 * (len(engine.WA_EARLY_AT) + 1)
        _assert_sequential(rows)

    @pytest.mark.parametrize("code", ["132001", "190", "smsto_wa_not_configured",
                                      "budget_exceeded", "smsto_wa_http_401"])
    async def test_setup_error_goes_straight_to_sms(self, env, wa, code):
        wa.results = [SendResult(ok=False, error_code=code, permanent=True)]
        cid = await _start(env)
        await drain(env)
        rows = await _rows(env, cid)
        assert [(r.channel, r.cycle_step) for r in rows] == [("whatsapp", 1), ("sms", 3)]
        assert len(wa.sent) == 1 and len(env.sms.sent) == 1
        ch = await _ch(env, cid)
        assert ch.wa_skip and ch.status == "fallback_sms"
        # SMS not confirmed within 60 s: the last WhatsApp step is skipped too
        # (setup broken) → the cycle stops with a clear error and "resend".
        await _tick(env, engine.SMS_DEADLINE_SECONDS)
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "all_steps_failed")
        assert len(wa.sent) == 1 and len(env.sms.sent) == 1
        async with env.factory() as db:
            view = await engine.status_view(db, await engine.get(db, cid))
        assert view["delivery_error"] == "otp_delivery_failed" and view["can_resend"]

    async def test_whatsapp_not_configured_sends_no_whatsapp_at_all(self, env, wa):
        wa.enabled = False
        cid = await _start(env)
        await drain(env)
        rows = await _rows(env, cid)
        assert [(r.channel, r.cycle_step) for r in rows] == [("sms", 3)]
        assert wa.sent == [] and len(env.sms.sent) == 1

    async def test_nothing_configured_refuses_at_start(self, env, wa):
        wa.enabled = False
        env.sms.enabled = False
        with pytest.raises(OtpError) as e:
            await _start(env)
        assert e.value.code == "otp_unavailable"

    async def test_full_fixed_plan_then_stop(self, env, wa):
        wa.default = ("failed", "smsto_wa_no_whatsapp")
        env.sms.results = [SendResult(ok=False, error_code="http_500", permanent=True)]
        cid = await _start(env, purpose="password_reset")
        await _tick(env, 100)
        rows = await _rows(env, cid)
        assert [(r.channel, r.cycle_step, r.result) for r in rows] == [
            ("whatsapp", 1, "failed"), ("whatsapp", 2, "failed"), ("sms", 3, "failed"),
            ("whatsapp", 4, "failed")]
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "all_steps_failed")
        await _tick(env, 120)
        assert len(await _rows(env, cid)) == 4
        _assert_sequential(rows)


@pytest.fixture()
def keys(monkeypatch):
    monkeypatch.setattr(settings, "TAWKED_API_KEY", "tk_test_x")
    monkeypatch.setattr(settings, "MSGPLUS_API_KEY", "mp_test_x")
    monkeypatch.setattr(settings, "MSGPLUS_SENDER_ID", "1")
    monkeypatch.setattr(settings, "MSGPLUS_TEMPLATE_ID", "2")
    monkeypatch.setattr(settings, "SMS_QUICKCONNECT_API_KEY", "qc_test_x")
    monkeypatch.setattr(settings, "SMS_TO_API_KEY", "smsto_test_x")
    monkeypatch.setattr(settings, "SMSTO_VERIFY_GUID", "guid-test-1")
    monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", True)
    monkeypatch.setattr(settings, "WHATSAPP_META_ENABLED", False)


@pytest.fixture()
def net(env, keys):
    """Real routers (SMS.to Verify WhatsApp + country SMS), fake network:
    every WhatsApp verification ends FAILED at SMS.to."""
    seen: list = []
    state = {"wa": "FAILED", "n": 0}

    def handler(req: httpx.Request):
        seen.append(req)
        host, path = req.url.host, req.url.path
        if host == "verifyapi.sms.to" and path.endswith("/create"):
            state["n"] += 1
            return httpx.Response(200, json={"success": True,
                                             "data": {"trackingId": f"t{state['n']}"}})
        if host == "verifyapi.sms.to":
            return httpx.Response(200, json={"success": True, "data": {
                "status": "active", "attempted_channels": [
                    {"channel": "whatsapp", "status": state["wa"]}]}})
        if host == "tawked.com":
            return httpx.Response(200, json={"id": "v1", "status": "pending"})
        if host == "sms.msgplus.tech":
            return httpx.Response(200, json={"success": True, "data": {"id": 77}})
        if host == "api.sms.to":
            return httpx.Response(200, json={"success": True, "message_id": "w1"})
        if req.method == "POST":  # Quick Connect
            return httpx.Response(201, json={"success": True, "data": {"id": "q1"}})
        return httpx.Response(200, json={"message": {"status": "sent"}})

    outbound_http.set_transport_for_tests(httpx.MockTransport(handler))
    providers.reset_defaults()
    yield type("Net", (), {"seen": seen, "state": state})
    outbound_http.set_transport_for_tests(None)
    providers.reset_defaults()


def _paid_posts(net):
    return [r for r in net.seen if r.method == "POST"]


class TestCountrySms:
    @pytest.mark.parametrize("phone,sms_host,provider", [
        (YE, "supabase.co", "quickconnect"), (SA, "tawked.com", "tawked_verify"),
        (SY, "sms.msgplus.tech", "msgplus"), (UK, "api.sms.to", "smsto")])
    async def test_whatsapp_fails_twice_then_the_country_sms(self, env, net, phone, sms_host,
                                                             provider):
        cid = await _start(env, phone=phone)
        await drain(env)
        await _tick(env, engine.WA_EARLY_AT[0])   # WA 1 read FAILED → WA 2
        await _tick(env, engine.WA_EARLY_AT[0])   # WA 2 read FAILED → SMS
        posts = _paid_posts(net)
        hosts = [r.url.host for r in posts]
        assert hosts[:2] == ["verifyapi.sms.to", "verifyapi.sms.to"]
        assert len(hosts) == 3 and sms_host in hosts[2]
        rows = await _rows(env, cid)
        assert [(r.channel, r.provider, r.result) for r in rows] == [
            ("whatsapp", "smsto_verify_whatsapp", "failed"),
            ("whatsapp", "smsto_verify_whatsapp", "failed"),
            ("sms", provider, None)]
        assert all(r.country == "SA" for r in rows)  # the challenge's country tag
        assert rows[0].provider_message_id != rows[1].provider_message_id
        if provider != "tawked_verify":  # send-only SMS carries FYONA's own code
            code = decrypt((await _ch(env, cid)).code_enc)
            assert code in posts[2].content.decode()
        _assert_sequential(rows)

    async def test_tawked_not_configured_whatsapp_cycle_continues(self, env, net, alerts,
                                                                   monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        cid = await _start(env, phone=SA)
        await _tick(env, 60)
        rows = await _rows(env, cid)
        assert [r.channel for r in rows] == ["whatsapp", "whatsapp", "whatsapp"]
        assert [r.cycle_step for r in rows] == [1, 2, 4]
        assert {r.url.host for r in _paid_posts(net)} == {"verifyapi.sms.to"}
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "all_steps_failed")
        assert alerts and alerts[0][0] == "otp_sms_provider_not_configured"
        assert "saudi" in alerts[0][1]
        assert await _events(env, cid, "sms_provider_not_configured")

    async def test_tawked_off_new_device_keeps_cycling_on_whatsapp(self, env, net, alerts,
                                                                   monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        cid = await _start(env, purpose="new_device", phone=SA)
        await _tick(env, 200)
        rows = await _rows(env, cid)
        assert [r.channel for r in rows] == ["whatsapp"] * engine.MAX_SENDS
        assert [r.cycle_step for r in rows] == [1, 2, 4, 5, 7, 8]
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "max_sends")
        assert len(alerts) == 1, "alerted once, not once per cycle"

    def test_routing_table_and_dry_run_per_country(self, net, monkeypatch):
        monkeypatch.setattr(settings, "TAWKED_SMS_ENABLED", False)
        assert providers.route_for(YE)["sms"] == "quickconnect"
        assert providers.route_for(SY)["sms"] == "msgplus"
        assert providers.route_for(UK)["sms"] == "smsto"
        sa = providers.route_for(SA)
        assert sa["sms"] == "tawked_verify" and sa["sms_ready"] is False
        plan = engine.plan_preview(SA, "signup")
        assert [(s["action"], s.get("channel")) for s in plan] == [
            ("send", "whatsapp"), ("send", "whatsapp"), ("skip", "sms"), ("send", "whatsapp"),
            ("stop", None)]
        plan = engine.plan_preview(UK, "new_device")
        assert [s.get("provider") for s in plan if s["action"] == "send"] == [
            "smsto_verify_whatsapp", "smsto_verify_whatsapp", "smsto"] * 2
        assert plan[-1] == {"pos": 7, "action": "stop", "reason": "max_sends"}
        assert net.seen == [], "a dry run contacts nobody"


class TestNewDevice:
    async def test_trusted_device_approves_no_whatsapp(self, env, wa):
        cid = await _start(env, purpose="new_device", channel="device")
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.status == "sent" and ch.channel == "device"
        # The trusted device fetched the code (approval route marks it delivered).
        async with env.factory() as db:
            c = await engine.get(db, cid)
            c.status = "delivered"
            await db.commit()
        await _tick(env, 150)
        assert wa.sent == [] and env.sms.sent == []

    async def test_not_approved_in_60s_starts_the_phone_cycle(self, env, wa):
        cid = await _start(env, purpose="new_device", channel="device")
        await drain(env)
        code = engine.reveal_code(await _ch(env, cid))
        await _tick(env, engine.DEVICE_WAIT_SECONDS - 1)
        assert wa.sent == []
        await _tick(env, 1)
        ch = await _ch(env, cid)
        assert ch.channel == "whatsapp" and len(wa.sent) == 1
        assert wa.sent[0]["code"] == code, "same code"
        assert engine.reveal_code(ch) == code, "the trusted device may still approve"

    async def test_i_dont_have_my_phone_starts_now(self, env, wa):
        cid = await _start(env, purpose="new_device", channel="device")
        await drain(env)
        env.clock.advance(5)
        async with env.factory() as db:
            await engine.resend(db, await engine.get(db, cid), "whatsapp",
                                has_trusted_device=True)
            await db.commit()
        await drain(env)
        ch = await _ch(env, cid)
        assert ch.channel == "whatsapp" and len(wa.sent) == 1 and ch.resend_count == 0

    async def test_no_trusted_device_wa_wa_sms_then_back_to_wa(self, env, wa):
        wa.results = [SendResult(ok=False, error_code="131026", permanent=True)] * 2
        env.sms.results = [SendResult(ok=False, error_code="http_500", permanent=True)]
        cid = await _start(env, purpose="new_device")
        await drain(env)
        rows = await _rows(env, cid)
        assert [(r.channel, r.cycle_step, r.result) for r in rows] == [
            ("whatsapp", 1, "failed"), ("whatsapp", 2, "failed"), ("sms", 3, "failed"),
            ("whatsapp", 4, None)]
        assert len({s["code"] for s in wa.sent + env.sms.sent}) == 1, "one code"
        _assert_sequential(rows)


class TestInvariants:
    async def test_never_two_sends_in_flight(self, env, wa):
        # SQLite has no row locks, so racing processors can lose updates here;
        # the parallel version runs on PostgreSQL (test_auth2_postgres.py,
        # test_full_cycle_under_parallel_processors_on_postgres).
        cid = await _start(env, purpose="new_device")
        for _ in range(300):
            env.clock.advance(1)
            for _ in range(2):
                await engine.process(cid)
            await engine.run_due()
            rows = await _rows(env, cid)
            assert sum(1 for r in rows if r.result is None) <= 1
        rows = await _rows(env, cid)
        assert len(rows) == engine.MAX_SENDS == len(wa.sent) + len(env.sms.sent)
        assert [r.channel for r in rows] == ["whatsapp", "whatsapp", "sms"] * 2
        _assert_sequential(rows)
        ch = await _ch(env, cid)
        assert ch.status in ("failed", "expired")

    async def test_nothing_after_a_late_delivery(self, env, wa):
        cid = await _start(env)
        await drain(env)
        await _tick(env, WA_DEADLINE)  # WA 1 no receipt → WA 2 in flight
        rows = await _rows(env, cid)
        assert len(rows) == 2
        wa.status[rows[0].provider_message_id] = ("delivered", None)
        async with env.factory() as db:
            await engine.apply_whatsapp_status(db, message_id=rows[0].provider_message_id,
                                               status="delivered")
            await db.commit()
        await _tick(env, 200)
        assert len(wa.sent) == 2 and env.sms.sent == []
        ch = await _ch(env, cid)
        assert ch.status == "delivered" and ch.next_action_at is None
        assert (await _rows(env, cid))[0].result == "delivered"

    async def test_nothing_after_verification(self, env, wa):
        cid = await _start(env)
        await drain(env)
        assert await _verify(env, cid, wa.last_code) == "ok"
        await _tick(env, 200)
        assert len(wa.sent) == 1 and env.sms.sent == []

    async def test_caps_end_the_cycle(self, env, wa, monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_CAP_PHONE", "3,10")
        cid = await _start(env)
        await _tick(env, 2 * WA_DEADLINE + engine.SMS_DEADLINE_SECONDS + 5)
        rows = await _rows(env, cid)
        assert [r.channel for r in rows] == ["whatsapp", "whatsapp", "sms"]
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "rate_limited")

    async def test_ttl_ends_the_cycle(self, env, wa, monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_TTL_SECONDS", 100)
        cid = await _start(env, purpose="new_device")
        await _tick(env, 300)
        ch = await _ch(env, cid)
        assert ch.status == "expired" and ch.code_enc is None
        assert len(wa.sent) + len(env.sms.sent) == 3  # t=0, 40, 80; none after 100 s

    async def test_resend_new_code_restarts_at_step_one(self, env, wa):
        wa.default = ("failed", "smsto_wa_x")
        env.sms.results = [SendResult(ok=False, error_code="http_500", permanent=True)]
        cid = await _start(env)
        await _tick(env, 80)
        assert (await _ch(env, cid)).status_reason == "all_steps_failed"
        old = wa.last_code
        async with env.factory() as db:
            await engine.resend(db, await engine.get(db, cid))
            await db.commit()
        await drain(env)
        rows = await _rows(env, cid)
        new_rows = [r for r in rows if r.cycle == 1]
        assert [(r.step, r.cycle_step) for r in new_rows][0] == (5, 1)
        assert wa.last_code != old
        assert await _verify(env, cid, old) == "otp_invalid_code"
        assert await _verify(env, cid, wa.last_code) == "ok"

    async def test_worker_resumes_after_a_crash_mid_send(self, env, wa):
        cid = await _start(env)
        # The process died after claiming step 1 (row «sending») and before
        # the provider's answer was recorded.
        async with env.factory() as db:
            ch = await engine.get(db, cid)
            d = await db.get(OtpDelivery, ch.current_delivery_id)
            d.status = "sending"
            ch.status = "sent"
            ch.delivery_deadline_at = engine.utcnow() + engine.timedelta(seconds=WA_DEADLINE)
            ch.next_action_at = ch.delivery_deadline_at
            await db.commit()
        await _tick(env, WA_DEADLINE - 1)
        assert wa.sent == [], "never re-sent blindly"
        await _tick(env, 1)
        rows = await _rows(env, cid)
        assert [(r.step, r.result, r.error_code) for r in rows][:1] == [
            (1, "unknown", "send_unconfirmed")]
        assert len(rows) == 2 and len(wa.sent) == 1

    async def test_worker_resumes_a_queued_step_once(self, env, wa):
        cid = await _start(env)
        await asyncio.gather(*(engine.process(cid) for _ in range(5)))
        await drain(env)
        assert len(wa.sent) == 1 and len(await _rows(env, cid)) == 1

    async def test_db_refuses_a_duplicate_step(self, env, wa):
        from sqlalchemy.exc import IntegrityError

        cid = await _start(env)
        async with env.factory() as db:
            db.add(OtpDelivery(challenge_id=cid, channel="sms", provider="smsto",
                               cost_usd=0, step=1))
            with pytest.raises(IntegrityError):
                await db.commit()


class TestAdminReport:
    async def test_delivery_report_aggregates_without_numbers(self, env, wa):
        from app.api.v1.admin_otp_delivery import delivery_report

        wa.results = [SendResult(ok=False, error_code="131026", permanent=True)]
        cid = await _start(env)
        await drain(env)
        rows = await _rows(env, cid)
        wa.status[rows[1].provider_message_id] = ("delivered", None)
        await _tick(env, 20)
        assert await _verify(env, cid, wa.last_code) == "ok"
        other = await _start(env, phone="+966551234567", ip="203.0.113.6",
                             device_id="dev-cycle-000002")
        await drain(env)
        async with env.factory() as db:
            rep = await delivery_report(db, 24)
        wa_row = next(r for r in rep["deliveries"] if r["channel"] == "whatsapp")
        assert wa_row["provider"] == "smsto_verify_whatsapp" and wa_row["country"] == "SA"
        assert (wa_row["sent"], wa_row["delivered"], wa_row["failed"],
                wa_row["in_flight"]) == (3, 1, 1, 1)
        assert wa_row["top_errors"] == [{"error_code": "131026", "count": 1}]
        assert rep["challenges"]["verified"] == 1
        assert rep["challenges"]["verified_after_fallback"] == 1
        blob = json.dumps(rep, default=str)
        assert SA not in blob and "966501234567" not in blob
        assert wa.last_code not in blob and str(other) not in blob and str(cid) not in blob

    async def test_route_needs_an_admin(self, env):
        r = await env.client.get("/admin/otp/delivery", params={"hours": 24})
        assert r.status_code in (401, 403)
