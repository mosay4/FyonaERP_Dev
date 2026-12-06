"""Country providers for OTP delivery (owner, 04-12).

* Saudi Arabia (+966): Tawked ONLY — WhatsApp (an approved authentication
  template carrying OUR code) and SMS (Tawked Verify: Tawked makes and checks
  that code; there is no sender ID to register).
* Syria (+963): MsgPlus SMS (template + sender id); WhatsApp stays on Meta.
* Yemen (+967): QuickConnect (unchanged); every other country unchanged.

Delivery truth: a provider's answer is recorded as it is. «accepted» means
the provider took the message, never «delivered». WhatsApp receipts come
from Tawked (webhook or a status read at the deadline). Tawked Verify SMS has
no handset receipt (charged when the network accepts it), so it stays
«accepted». MsgPlus reports per-message success/failure counts, read once
the message is processed.

Message ids carry the provider: ``tkv:<id>`` (Tawked Verify), ``mp:<id>``
(MsgPlus); Tawked WhatsApp ids are kept as Tawked returns them.
Never logs codes, keys or full numbers.
"""

from __future__ import annotations

import time
from typing import Optional

from app.core import outbound_http
from app.core.config import settings
from app.core.logging import get_logger

from .secrets_box import mask_e164

logger = get_logger("otp_regional")

TAWKED_VERIFY = "tkv:"
MSGPLUS = "mp:"


def digits(e164: str) -> str:
    return "".join(ch for ch in (e164 or "") if ch.isdigit())


def dial_codes(raw: Optional[str]) -> tuple[str, ...]:
    return tuple(c.strip().lstrip("+") for c in (raw or "").split(",") if c.strip())


def matches(to_e164: str, raw_codes: Optional[str]) -> bool:
    d = digits(to_e164)
    return any(d.startswith(c) for c in dial_codes(raw_codes))


def _lang(locale: str) -> str:
    return "en" if (locale or "").lower().startswith("en") else "ar"


def _json(resp) -> dict:
    try:
        data = resp.json()
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def _inner(data: dict) -> dict:
    inner = data.get("data")
    return inner if isinstance(inner, dict) else data


def _error(data: dict) -> tuple[Optional[str], str]:
    err = data.get("error")
    if isinstance(err, dict):
        return (str(err.get("code")) if err.get("code") is not None else None,
                str(err.get("message") or "")[:200])
    if isinstance(err, str):
        return err[:60], str(data.get("message") or "")[:200]
    return None, str(data.get("message") or "")[:200]


def _result(**kw):
    from .providers import SendResult  # late: providers imports this module
    return SendResult(**kw)


def _tawked_headers() -> dict:
    return {"Authorization": f"Bearer {settings.TAWKED_API_KEY}",
            "Accept": "application/json"}


def _tawked_url(path: str) -> str:
    return f"{settings.TAWKED_BASE_URL.rstrip('/')}/{path.lstrip('/')}"


class TawkedWhatsAppProvider:
    """Our code in Tawked's WhatsApp authentication template."""
    name = "tawked_whatsapp"
    channel = "whatsapp"
    # Not set up yet (no number / template in the Tawked console): the code
    # goes by SMS at once instead of «WhatsApp setup error, no code».
    unconfigured_code = "tawked_not_configured"

    def configured(self) -> bool:
        return bool(settings.TAWKED_API_KEY and settings.TAWKED_WA_TEMPLATE)

    @staticmethod
    def build_payload(to_e164: str, code: str, locale: str) -> dict:
        return {"to": "+" + digits(to_e164), "template": settings.TAWKED_WA_TEMPLATE,
                "lang": _lang(locale), "params": {"code": code}}

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None, **_ignored) -> object:
        if not self.configured():
            return _result(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", _tawked_url("whatsapp/messages"), idempotent=False,
                label="tawked_whatsapp", headers=_tawked_headers(),
                json=self.build_payload(to_e164, code, locale))
        except outbound_http.OutboundError as exc:
            return _result(ok=False, error_code=f"transport_{exc.kind}",
                           permanent=exc.kind == "unconfirmed")
        data = _json(resp)
        body = _inner(data)
        mid = body.get("id") or body.get("message_id")
        status = str(body.get("status") or "").lower()
        if 200 <= resp.status_code < 300 and mid and status != "failed":
            logger.info("tawked_whatsapp_accepted", to=mask_e164(to_e164))
            return _result(ok=True, message_id=str(mid))
        code_, title = _error(data)
        transient = resp.status_code >= 500 or resp.status_code == 429
        logger.warning("tawked_whatsapp_failed", to=mask_e164(to_e164),
                       http=resp.status_code, error=code_)
        return _result(ok=False, error_code=f"tawked_{code_ or 'http_' + str(resp.status_code)}",
                       error_title=title, permanent=not transient)

    async def fetch_status(self, message_id: str) -> Optional[tuple[str, Optional[str]]]:
        """Tawked's own status of the message (kept 48 h): accepted, sent,
        delivered, read or failed (with its error code)."""
        if not settings.TAWKED_API_KEY or not message_id:
            return None
        try:
            resp = await outbound_http.request(
                "GET", _tawked_url(f"whatsapp/messages/{message_id}"), idempotent=True,
                label="tawked_whatsapp_status", retries=0, timeout=5.0,
                headers=_tawked_headers())
        except outbound_http.OutboundError:
            return None
        if resp.status_code != 200:
            return None
        body = _inner(_json(resp))
        status = str(body.get("status") or "").lower()
        if not status:
            return None
        code_, _title = _error(body)
        return status, (f"tawked_{code_}" if code_ else None)


class TawkedVerifySms:
    """Saudi SMS through Tawked Verify. Tawked makes the code and checks it
    (``check``); the engine accepts it next to its own code."""
    name = "tawked_verify"
    channel = "sms"

    def configured(self) -> bool:
        return bool(settings.TAWKED_API_KEY and settings.TAWKED_SMS_ENABLED)

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None, **_ignored) -> object:
        if not self.configured():
            return _result(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", _tawked_url("verify/start"), idempotent=False,
                label="tawked_verify", headers=_tawked_headers(),
                # autofill "none" (official option, owner 04-12): only the
                # code text, no «@domain #code» line (and one segment less).
                json={"to": "+" + digits(to_e164), "channel": "sms", "lang": _lang(locale),
                      "autofill": "none"})
        except outbound_http.OutboundError as exc:
            return _result(ok=False, error_code=f"transport_{exc.kind}", permanent=True)
        data = _json(resp)
        body = _inner(data)
        vid = body.get("id") or body.get("verification_id")
        status = str(body.get("status") or "").lower()
        if 200 <= resp.status_code < 300 and vid and status not in ("failed", "canceled"):
            logger.info("sms_accepted", provider="tawked", to=mask_e164(to_e164))
            return _result(ok=True, message_id=f"{TAWKED_VERIFY}{vid}")
        code_, title = _error(data)
        logger.warning("sms_send_failed", provider="tawked", to=mask_e164(to_e164),
                       http=resp.status_code, error=code_)
        return _result(ok=False, error_code=f"tawked_{code_ or 'http_' + str(resp.status_code)}",
                       error_title=title, permanent=True)

    @staticmethod
    async def check(message_id: str, code: str) -> Optional[bool]:
        """True = Tawked accepted the code; False = refused; None = no answer."""
        if not message_id.startswith(TAWKED_VERIFY) or not settings.TAWKED_API_KEY:
            return None
        try:
            resp = await outbound_http.request(
                "POST", _tawked_url("verify/check"), idempotent=False,
                label="tawked_verify_check", retries=0, timeout=6.0,
                headers=_tawked_headers(),
                json={"id": message_id[len(TAWKED_VERIFY):], "code": code})
        except outbound_http.OutboundError:
            return None
        if resp.status_code >= 500 or resp.status_code == 429:
            return None
        body = _inner(_json(resp))
        status = str(body.get("status") or "").lower()
        if (200 <= resp.status_code < 300
                and (status in ("verified", "approved") or body.get("verified") is True
                     or body.get("valid") is True)):
            return True
        return False


async def tawked_sms_status(message_id: str) -> Optional[tuple[str, Optional[str]]]:
    """Tawked Verify gives no handset receipt: «pending» = sent to the
    network (never «delivered»), «failed» = the send failed (refunded)."""
    if not message_id.startswith(TAWKED_VERIFY) or not settings.TAWKED_API_KEY:
        return None
    try:
        resp = await outbound_http.request(
            "GET", _tawked_url(f"verify/{message_id[len(TAWKED_VERIFY):]}"), idempotent=True,
            label="tawked_verify_status", retries=0, timeout=5.0, headers=_tawked_headers())
    except outbound_http.OutboundError:
        return None
    if resp.status_code != 200:
        return None
    status = str(_inner(_json(resp)).get("status") or "").lower()
    if status == "failed":
        return "failed", "tawked_send_failed"
    if status in ("pending", "verified", "too_many_attempts", "invalid_code"):
        return "sent", None
    return None


class MsgPlusProvider:
    """Syrian SMS through MsgPlus: an approved template whose [[P1]] is the
    code, sent from the account's sender id."""
    name = "msgplus"
    channel = "sms"

    def configured(self) -> bool:
        return bool(settings.MSGPLUS_API_KEY and settings.MSGPLUS_SENDER_ID
                    and settings.MSGPLUS_TEMPLATE_ID)

    def _headers(self) -> dict:
        return {"Authorization": f"Bearer {settings.MSGPLUS_API_KEY}",
                "Accept": "application/json", "X-Timestamp": str(int(time.time()))}

    @staticmethod
    def build_payload(to_e164: str, code: str) -> dict:
        return {"sender_id": int(settings.MSGPLUS_SENDER_ID),
                "template_id": int(settings.MSGPLUS_TEMPLATE_ID),
                "numbers": [digits(to_e164)], "vars": {"P1": code}}

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None, **_ignored) -> object:
        if not self.configured():
            return _result(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", f"{settings.MSGPLUS_BASE_URL.rstrip('/')}/send", idempotent=False,
                label="msgplus", headers=self._headers(),
                json=self.build_payload(to_e164, code))
        except outbound_http.OutboundError as exc:
            return _result(ok=False, error_code=f"transport_{exc.kind}", permanent=True)
        data = _json(resp)
        body = _inner(data)
        log_id = body.get("sms_log_id") or data.get("sms_log_id") or body.get("id")
        if (200 <= resp.status_code < 300 and data.get("success", True) is not False
                and log_id):
            logger.info("sms_accepted", provider="msgplus", to=mask_e164(to_e164))
            return _result(ok=True, message_id=f"{MSGPLUS}{log_id}")
        code_, title = _error(data)
        logger.warning("sms_send_failed", provider="msgplus", to=mask_e164(to_e164),
                       http=resp.status_code, error=code_)
        return _result(ok=False, error_code=f"msgplus_{code_ or 'http_' + str(resp.status_code)}",
                       error_title=title, permanent=True)

    async def fetch_status(self, message_id: str) -> Optional[tuple[str, Optional[str]]]:
        """``done`` + failed only → failed; ``done`` + a success → sent (MsgPlus
        does not say «handset delivered»); anything else → still pending."""
        if not message_id.startswith(MSGPLUS) or not self.configured():
            return None
        try:
            resp = await outbound_http.request(
                "GET", f"{settings.MSGPLUS_BASE_URL.rstrip('/')}/sms/"
                       f"{message_id[len(MSGPLUS):]}/status",
                idempotent=True, label="msgplus_status", retries=0, timeout=5.0,
                headers=self._headers())
        except outbound_http.OutboundError:
            return None
        if resp.status_code != 200:
            return None
        body = _inner(_json(resp))
        status = str(body.get("status") or "").lower()
        try:
            ok = int(body.get("success_count") or 0)
            bad = int(body.get("failed_count") or 0)
        except (TypeError, ValueError):
            return None
        delivered = body.get("delivered_count")
        if status in ("done", "completed", "finished"):
            if delivered not in (None, "") and str(delivered).isdigit() and int(delivered) > 0:
                return "delivered", None
            if ok > 0:
                return "sent", None
            if bad > 0:
                return "failed", "msgplus_failed"
        return None


# ── SMS.to Verify API: WhatsApp for every country (owner, 04-12) ──
SMSTO_VERIFY = "stv:"
SMSTO_MAX_CHANNEL_EXPIRY = 60  # the console default; see SMSTO_VERIFY_EXPIRY_SECONDS
# SMS.to's answer when the code is right or wrong but its time is over.
SMSTO_EXPIRED = "expired"


def smsto_channel_expiry() -> int:
    """Seconds for the WhatsApp channel: the Verify application's expiry
    (set in the SMS.to console), never more than our own code lifetime."""
    configured = int(getattr(settings, "SMSTO_VERIFY_EXPIRY_SECONDS", 0) or SMSTO_MAX_CHANNEL_EXPIRY)
    return max(30, min(int(settings.AUTH_OTP_TTL_SECONDS), configured))


def _smsto_headers() -> dict:
    return {"Authorization": f"Bearer {settings.SMS_TO_API_KEY}",
            "Accept": "application/json", "Content-Type": "application/json"}


def _smsto_verify_url(path: str) -> str:
    return f"{settings.SMSTO_VERIFY_BASE_URL.rstrip('/')}/{path.lstrip('/')}"


# attempted_channels[].status → our WhatsApp status words.
_SMSTO_CHANNEL = {"delivered": "delivered", "seen": "read",
                  "failed": "failed", "rejected": "failed", "expired": "failed"}
_SMSTO_FINAL_FAILED = frozenset({"failed", "rejected", "expired", "cancelled"})


class SmsToVerifyWhatsApp:
    """WhatsApp through the SMS.to Verify API, carrying OUR code (the
    ``code`` field: one code per challenge, whatever channel delivers it,
    checked by our server). The verification lists WhatsApp ONLY: SMS.to
    never falls back to its own SMS — the country's SMS provider does that
    (Tawked / Quick Connect / MsgPlus / SMS.to international) when WhatsApp
    really failed or its delivery deadline passed undelivered.

    SMS.to documents no webhook signature, so its status is READ from the
    API (authenticated) at the deadline instead of trusted from a callback.
    """
    name = "smsto_verify_whatsapp"
    channel = "whatsapp"
    # No Verify application yet: the code goes by the country's SMS at once.
    unconfigured_code = "smsto_wa_not_configured"

    def configured(self) -> bool:
        return bool(settings.SMS_TO_API_KEY and settings.SMSTO_VERIFY_GUID
                    and settings.SMSTO_VERIFY_WHATSAPP_ENABLED)

    @staticmethod
    def build_payload(to_e164: str, code: str, locale: str,
                      reference: Optional[str] = None) -> dict:
        payload = {
            "guid": settings.SMSTO_VERIFY_GUID,
            "recipient": "+" + digits(to_e164),
            "channels": [{"channel": "whatsapp", "priority": 1,
                          # Must match the application's expiry in the
                          # SMS.to console (60 s refused anything longer,
                          # 04-12); our code's own lifetime is ours.
                          "expiry_time": smsto_channel_expiry()}],
        }
        if settings.SMSTO_VERIFY_CUSTOM_CODE:
            payload["code"] = code  # only once SMS.to allows it on the account
        if reference:
            payload["reference"] = reference
        if _lang(locale) == "en":
            payload["message_language"] = "en"  # Arabic: the application's default template
        return payload

    @staticmethod
    def makes_own_code() -> bool:
        """SMS.to generates the WhatsApp code and checks it (owner 04-12):
        FYONA accepts it only on SMS.to's own confirmation."""
        return not settings.SMSTO_VERIFY_CUSTOM_CODE

    @staticmethod
    async def check(message_id: str, code: str):
        """SMS.to's verdict on a code typed by the user: True only on its
        explicit success; None when SMS.to could not be asked (no answer);
        SMSTO_EXPIRED when SMS.to's own time for the code is over (06-12: the
        first code typed after one minute looked like a wrong code)."""
        if not (message_id or "").startswith(SMSTO_VERIFY) or not settings.SMS_TO_API_KEY:
            return None
        vid = message_id[len(SMSTO_VERIFY):]
        try:
            resp = await outbound_http.request(
                "POST", _smsto_verify_url("verifications/confirm"), idempotent=False,
                label="smsto_verify_confirm", retries=0, timeout=6.0,
                headers=_smsto_headers(),
                json={"id": vid, "verification_id": vid, "password": code})
        except outbound_http.OutboundError:
            return None
        if resp.status_code >= 500 or resp.status_code == 429:
            return None
        data = _json(resp)
        if 200 <= resp.status_code < 300 and data.get("success") is True:
            return True
        errors = data.get("errors") if isinstance(data.get("errors"), dict) else {}
        said = f"{data.get('message') or ''} {errors.get('message') or ''}".lower()
        if str(errors.get("code") or "") == "9140" or "expired" in said:
            return SMSTO_EXPIRED
        return False

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None, **_ignored) -> object:
        if not self.configured():
            return _result(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", _smsto_verify_url("verifications/create"), idempotent=False,
                label="smsto_verify", headers=_smsto_headers(),
                json=self.build_payload(to_e164, code, locale))
        except outbound_http.OutboundError as exc:
            return _result(ok=False, error_code=f"transport_{exc.kind}",
                           permanent=exc.kind == "unconfirmed")
        data = _json(resp)
        body = _inner(data)
        tracking = body.get("trackingId") or body.get("tracking_id") or body.get("id")
        if 200 <= resp.status_code < 300 and data.get("success") is not False and tracking:
            logger.info("smsto_wa_accepted", to=mask_e164(to_e164))
            return _result(ok=True, message_id=f"{SMSTO_VERIFY}{tracking}")
        transient = resp.status_code >= 500 or resp.status_code == 429
        title = str(data.get("message") or "")[:200]
        logger.warning("smsto_wa_failed", to=mask_e164(to_e164), http=resp.status_code)
        # Any refusal (no WhatsApp, balance, validation) → the country's SMS.
        return _result(ok=False, error_code=f"smsto_wa_http_{resp.status_code}",
                       error_title=title, permanent=not transient)

    async def fetch_status(self, message_id: str) -> Optional[tuple[str, Optional[str]]]:
        """The verification's real WhatsApp status, read from SMS.to:
        DELIVERED → delivered, SEEN → read, FAILED/REJECTED/EXPIRED (or the
        whole verification failed) → failed; anything else → still accepted."""
        if not (message_id or "").startswith(SMSTO_VERIFY) or not settings.SMS_TO_API_KEY:
            return None
        vid = message_id[len(SMSTO_VERIFY):]
        try:
            resp = await outbound_http.request(
                "GET", _smsto_verify_url(f"verifications/{vid}"), idempotent=True,
                label="smsto_verify_status", headers=_smsto_headers())
        except outbound_http.OutboundError:
            return None
        if resp.status_code != 200:
            return None
        body = _inner(_json(resp))
        seen = None
        for att in body.get("attempted_channels") or []:
            if not isinstance(att, dict) or str(att.get("channel") or "").lower() != "whatsapp":
                continue
            mapped = _SMSTO_CHANNEL.get(str(att.get("status") or "").lower())
            if mapped == "read" or (mapped == "delivered" and seen != "read"):
                seen = mapped
            elif mapped == "failed" and seen is None:
                seen = "failed"
        if seen in ("delivered", "read"):
            return seen, None
        overall = str(body.get("status") or "").lower()
        if seen == "failed" or overall in _SMSTO_FINAL_FAILED:
            reason = str(body.get("failed_reason")
                         or ("channel_failed" if seen == "failed" else overall) or "failed")[:40]
            return "failed", f"smsto_wa_{reason}"
        return "accepted", None
