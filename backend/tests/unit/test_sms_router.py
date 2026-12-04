"""Yemen (+967) OTP SMS goes through Quick Connect; the world through SMS.to."""
import asyncio

from app.domain.services.otp import providers
from app.domain.services.otp.providers import QuickConnectProvider, SendResult, SmsRouter


class Fake:
    def __init__(self, ok=True, configured=True):
        self.ok, self._configured, self.calls = ok, configured, []

    def configured(self):
        return self._configured

    async def send_code(self, *, to_e164, code, locale, callback_url=None, app_hash=None):
        self.calls.append(to_e164)
        return SendResult(ok=self.ok, message_id="m1" if self.ok else None,
                          error_code=None if self.ok else "x")


def _send(router, to):
    return asyncio.run(router.send_code(to_e164=to, code="123456", locale="ar"))


def test_yemen_goes_to_quickconnect_and_world_to_smsto():
    local, world = Fake(), Fake()
    router = SmsRouter(local, world)
    assert _send(router, "+967771234567").ok
    assert _send(router, "+447700900123").ok
    assert local.calls == ["+967771234567"]
    assert world.calls == ["+447700900123"]


def test_quickconnect_failure_never_goes_to_smsto():
    """Owner, 04-12: Yemen SMS is Quick Connect only."""
    local, world = Fake(ok=False), Fake()
    assert not _send(SmsRouter(local, world), "+967771234567").ok
    assert local.calls and world.calls == []


def test_unconfigured_quickconnect_has_no_substitute_for_yemen():
    local, world = Fake(configured=False), Fake()
    result = _send(SmsRouter(local, world), "+967771234567")
    assert not result.ok and result.error_code == "yemen_sms_not_configured"
    assert local.calls == [] and world.calls == []


def test_quickconnect_payload_uses_national_number():
    body = QuickConnectProvider.build_payload("+967771234567", "123456", "ar")
    assert body["to"] == "771234567" and body["channel"] == "sms"
    assert "123456" in body["body"]


def test_registry_uses_router():
    providers.reset_defaults()
    assert isinstance(providers.get("sms"), SmsRouter)


def test_renewal_base_is_the_running_package_end():
    from datetime import datetime, timedelta, timezone
    from types import SimpleNamespace
    from app.domain.services.section_entitlements import activate, renewal_base
    now = datetime(2026, 12, 2, tzinfo=timezone.utc)
    org = SimpleNamespace(section_subscriptions={}, subscription_plan=None,
                          subscription_status=None, subscription_start_date=None,
                          subscription_end_date=None, trial_end_date=None,
                          has_used_free_plan=False)
    assert renewal_base(org, "premium", now) is None
    _, first_end = activate(org, "premium", days=365, now=now)
    assert renewal_base(org, "premium", now) == first_end
    _, end = activate(org, "premium", days=365, now=now)
    assert end == first_end + timedelta(days=365)


def test_code_sms_is_the_owners_two_lines_without_hash():
    assert providers.sms_text("858679", "ar", "jgbz5yH+rlW") == "FYONA ERP\nرمز التحقق 858679 صالح لمدة 5 دقائق."
    assert "jgbz" not in providers.sms_text("858679", "en", "jgbz5yH+rlW")


def test_quickconnect_201_with_nested_id_is_success():
    assert providers._qc_message_id({"success": True, "data": {"id": "abc"}}) == "abc"
    assert providers._qc_message_id({"data": [{"id": "x1"}]}) == "x1"
    assert providers._qc_message_id({"success": True}) is None
