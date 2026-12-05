"""OTP abuse limits and cost caps (owner 05-12 c).

Requests (what the user asks for) and paid messages (what providers send)
are limited separately; SMS has its own share; IP limits respect shared
networks; every provider has a daily cost cap with an admin warning.
Mocked providers only: nothing leaves the process."""

import pytest
from sqlalchemy import select

from app.core.config import settings
from app.domain.entities.auth2_entities import OtpEvent
from app.domain.services.otp import costs, engine
from app.domain.services.otp.engine import OtpError
from app.domain.services.otp.providers import SendResult

from tests.unit.auth2_support import drain, env  # noqa: F401
from tests.unit.test_otp_delivery_cycle import (  # noqa: F401
    SA, WA_DEADLINE, _ch, _events, _rows, _start, _tick, _verify, alerts, wa)

FULL_CYCLE = 3 * WA_DEADLINE + engine.SMS_DEADLINE_SECONDS + 10


async def _try_start(env, **kw):
    try:
        return await _start(env, **kw)
    except OtpError as exc:
        return exc.code


async def _resend(env, cid, channel=None):
    async with env.factory() as db:
        ch = await engine.get(db, cid, lock=True)
        try:
            await engine.resend(db, ch, channel)
            await db.commit()
            return "ok"
        except OtpError as exc:
            await db.rollback()
            return exc.code


class TestRequestsAndPaidMessagesAreSeparate:
    async def test_one_failing_cycle_uses_one_request(self, env, wa, monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_REQ_CAP_PHONE", "2,5")
        monkeypatch.setattr(settings, "AUTH_OTP_CAP_PHONE", "12,24")
        cid = await _start(env)
        await _tick(env, FULL_CYCLE)
        rows = await _rows(env, cid)
        # WhatsApp, WhatsApp, SMS, WhatsApp: 4 paid messages ...
        assert [r.channel for r in rows] == ["whatsapp", "whatsapp", "sms", "whatsapp"]
        # ... but only ONE request: the user can still ask again.
        assert await _resend(env, cid) == "ok"
        # The second request was the last one this hour.
        assert await _try_start(env, purpose="password_reset") == "otp_rate_limited"

    async def test_paid_limit_stops_the_cycle_not_the_request_limit(self, env, wa,
                                                                    monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_CAP_PHONE", "3,10")
        cid = await _start(env)
        await _tick(env, FULL_CYCLE)
        assert [r.channel for r in await _rows(env, cid)] == ["whatsapp", "whatsapp", "sms"]
        ch = await _ch(env, cid)
        assert (ch.status, ch.status_reason) == ("failed", "rate_limited")

    async def test_sms_share_used_up_whatsapp_carries_on(self, env, wa, monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_SMS_CAP_PHONE", "0,0")
        cid = await _start(env)
        await _tick(env, FULL_CYCLE)
        rows = await _rows(env, cid)
        assert env.sms.sent == []
        assert [r.channel for r in rows if r.status != "skipped"] == ["whatsapp"] * 3
        assert await _events(env, cid, "sms_limit_reached")

    async def test_user_sms_request_respects_the_sms_share(self, env, wa, monkeypatch):
        wa.default = ("failed", "smsto_wa_x")
        env.sms.results = [SendResult(ok=False, error_code="http_500", permanent=True)]
        cid = await _start(env)
        await _tick(env, FULL_CYCLE)
        assert (await _ch(env, cid)).status == "failed"
        monkeypatch.setattr(settings, "AUTH_OTP_SMS_CAP_PHONE", "1,1")
        assert await _resend(env, cid, "sms") in ("otp_rate_limited", "sms_not_allowed")
        assert len(env.sms.sent) == 1


class TestSharedNetworks:
    async def test_many_requests_one_ip_but_not_many_numbers(self, env, wa, monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_IP_DISTINCT_NUMBERS", "3,10")
        ip = "198.51.100.7"  # one carrier / office NAT
        for i in range(3):
            got = await _try_start(env, phone=f"+96650123450{i}", ip=ip,
                                   device_id=f"dev-shared-00000{i}")
            assert not isinstance(got, str), got
        # A 4th different number from the same IP: refused (SMS pumping) ...
        assert await _try_start(env, phone="+966501234509", ip=ip,
                                device_id="dev-shared-000009") == "otp_rate_limited"
        # ... while a number already seen on this IP may still ask again.
        got = await _try_start(env, phone="+966501234500", ip=ip, purpose="password_reset",
                               device_id="dev-shared-000000")
        assert not isinstance(got, str), got


class TestNoDoubleSessions:
    async def test_same_request_again_reuses_the_live_code(self, env, wa):
        first = await _start(env, payload={"name": "A"})
        await drain(env)
        again = await _start(env, payload={"name": "A"})
        await drain(env)
        assert again == first and len(wa.sent) == 1
        assert await _events(env, first, "duplicate_request")

    async def test_new_request_ends_the_older_session(self, env, wa):
        old = await _start(env, payload={"name": "A"})
        await drain(env)
        old_code = wa.last_code
        new = await _start(env, payload={"name": "B"})
        await drain(env)
        assert new != old
        ch = await _ch(env, old)
        assert (ch.status, ch.status_reason) == ("expired", "superseded")
        assert ch.next_action_at is None and ch.code_enc is None
        assert await _verify(env, old, old_code) == "otp_expired"
        assert await _verify(env, new, wa.last_code) == "ok"

    async def test_old_code_dies_with_a_resend(self, env, wa):
        cid = await _start(env)
        await drain(env)
        old_code = wa.last_code
        env.clock.advance(31)
        assert await _resend(env, cid) == "ok"
        await drain(env)
        assert wa.last_code != old_code
        assert await _verify(env, cid, old_code) == "otp_invalid_code"
        assert await _verify(env, cid, wa.last_code) == "ok"
        assert await _verify(env, cid, wa.last_code) == "otp_already_used"

    async def test_late_delivery_never_revives_an_expired_code(self, env, wa):
        cid = await _start(env)
        await drain(env)
        code = wa.last_code
        message_id = (await _rows(env, cid))[0].provider_message_id
        env.clock.advance(settings.AUTH_OTP_TTL_SECONDS + 1)
        async with env.factory() as db:
            await engine.apply_whatsapp_status(db, message_id=message_id, status="delivered")
            await db.commit()
        assert await _verify(env, cid, code) == "otp_expired"


class TestProviderBudgets:
    async def test_full_provider_is_skipped_and_admin_told_once(self, env, wa, alerts,
                                                                monkeypatch):
        monkeypatch.setattr(settings, "AUTH_OTP_PROVIDER_DAILY_USD", '{"smsto": 0}')
        costs._table.cache_clear()
        cid = await _start(env)
        await _tick(env, FULL_CYCLE)
        assert env.sms.sent == []
        assert [r.channel for r in await _rows(env, cid)
                if r.status != "skipped"] == ["whatsapp"] * 3
        second = await _start(env, phone="+966501234598", device_id="dev-budget-000002")
        await _tick(env, FULL_CYCLE)
        assert env.sms.sent == [] and second
        reached = [t for t, d in alerts if t == "otp_budget_reached"]
        assert len(reached) == 1 and "p:smsto" in [d for t, d in alerts
                                                     if t == "otp_budget_reached"][0]

    async def test_warning_near_the_cap_once_a_day(self, env, wa, alerts, monkeypatch):
        est = costs.estimate("whatsapp", "SA")
        monkeypatch.setattr(settings, "AUTH_OTP_PROVIDER_DAILY_USD",
                            '{"smsto_verify_whatsapp": %s}' % (est * 3))
        costs._table.cache_clear()
        await _start(env)
        await drain(env)
        assert not [t for t, _ in alerts if t == "otp_budget_near_limit"]
        await _start(env, phone="+966501234597", device_id="dev-budget-000003")
        await drain(env)
        await _start(env, phone="+966501234596", device_id="dev-budget-000004")
        await drain(env)  # 3 × est: past 80 %
        near = [d for t, d in alerts if t == "otp_budget_near_limit"]
        assert len(near) == 1 and "p:smsto_verify_whatsapp" in near[0]
        async with env.factory() as db:
            keys = (await db.execute(select(OtpEvent.dedupe_key).where(
                OtpEvent.kind == "budget_alert"))).scalars().all()
        assert any(k.startswith("budget_warn:p:smsto_verify_whatsapp:") for k in keys)

    async def test_admin_can_set_a_provider_cap(self, env):
        async with env.factory() as db:
            await costs.set_budget(db, "p:tawked_verify", daily_usd=0.5, monthly_usd=None)
            await db.commit()
            assert await costs.provider_daily_cap(db, "tawked_verify") == 0.5
            assert await costs.provider_daily_cap(db, "msgplus") == pytest.approx(
                settings.AUTH_OTP_PROVIDER_DAILY_DEFAULT_USD)
            with pytest.raises(ValueError):
                await costs.set_budget(db, "bogus", daily_usd=1, monthly_usd=None)
