"""Message providers for OTP delivery.

``MessageProvider`` is the abstraction; ``WhatsAppCloudProvider`` and
``SmsToProvider`` are the implementations; ``registry`` maps a channel to its
provider (tests or future providers call :func:`register`).

Providers never log codes, tokens or full phone numbers.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional, Protocol

from app.core import outbound_http
from app.core.config import settings
from app.core.logging import get_logger

from . import regional
from .secrets_box import mask_e164

logger = get_logger("otp_providers")


@dataclass
class SendResult:
    ok: bool
    message_id: Optional[str] = None
    error_code: Optional[str] = None
    error_title: Optional[str] = None
    permanent: bool = False
    cost_usd: Optional[float] = None


class MessageProvider(Protocol):
    name: str
    channel: str

    def configured(self) -> bool: ...

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None) -> SendResult: ...


# ── Meta error classification ──
# Permanent for THIS recipient/message: retrying WhatsApp is pointless; the
# SMS fallback rules decide what happens next.
META_PERMANENT = frozenset({
    100,      # invalid parameter (e.g. malformed number)
    131008,   # required parameter missing
    131009,   # parameter value invalid
    131021,   # recipient cannot be sender
    131026,   # message undeliverable (not on WhatsApp / old app / ToS)
    131030,   # recipient not in allowed list (test number)
    131031,   # business account locked
    131037,   # display name not approved
    131042,   # payment issue
    131045,   # certificate / registration issue
    131047,   # re-engagement window
    131049,   # not delivered to maintain ecosystem engagement
    131050,   # user stopped messages
    131051,   # unsupported message type
    131053,   # media upload error
    132000,   # template param count mismatch
    132001,   # template does not exist (or not approved for language)
    132005,   # translated text too long
    132007,   # template format policy
    132012,   # template parameter format mismatch
    132015,   # template paused
    132016,   # template disabled
    133010,   # sender phone number not registered
    130497,   # country restricted
    190,      # access token expired / invalid
    10, 200,  # permission errors
    368,      # temporarily blocked for policy violations
    470,
})
# Transient: retried on WhatsApp within the delivery window.
META_TEMPORARY = frozenset({
    1, 2, 4, 17, 341, 80007,
    130429,   # rate limit hit
    131000,   # something went wrong
    131016,   # service unavailable
    131048,   # spam rate limit
    131056,   # pair rate limit
    133004,   # server temporarily unavailable
})

# The ONLY permanent failures that justify an SMS: about this recipient (not
# on WhatsApp / not reachable there). Everything else permanent is our setup
# (template not approved, token, permissions, account, number, budget...):
# an SMS would just burn credit on a Meta misconfiguration.
META_RECIPIENT = frozenset({
    131026,   # undeliverable: not on WhatsApp / old app
    131049,   # not delivered (ecosystem engagement)
    131050,   # user stopped messages from this business
    130497,   # business may not message users in this country
})


# Meta says the account may not send at all (health_status BLOCKED): the
# message would be accepted and silently dropped. Not the user's fault, and
# the code still has to reach them: SMS is allowed.
WA_BLOCKED = "wa_blocked"


def sms_fallback_allowed(error_code: Optional[str]) -> bool:
    """May a WhatsApp failure with [error_code] lead to an SMS?

    None (silent timeout, receipts proven), recipient errors and transient
    outages (Meta down / rate limited, retries exhausted) -> yes. Setup and
    configuration errors -> never."""
    if error_code is None:
        return True
    raw = str(error_code)
    if raw.startswith("transport_") or raw in ("no_message_id", WA_BLOCKED):
        return True
    if raw.startswith("tawked_"):
        # Owner, 04-12: a failed WhatsApp goes straight to SMS (Tawked).
        return True
    if raw.startswith("smsto_wa_"):
        # SMS.to WhatsApp refused / failed / not set up: the country's SMS.
        return True
    if raw.startswith("http_"):
        try:
            status = int(raw[5:])
        except ValueError:
            return False
        return status >= 500 or status == 429
    try:
        num = int(raw)
    except ValueError:
        return False  # not_configured, budget_exceeded, ...
    return num in META_RECIPIENT or num in META_TEMPORARY


WA_SETUP_CODES = frozenset({"not_configured", "budget_exceeded", WA_BLOCKED})


def whatsapp_setup_error(error_code: Optional[str]) -> bool:
    """Is this WhatsApp failure OUR setup (template / token / account / not
    configured / budget)? Owner 05-12: such errors skip the remaining
    WhatsApp steps of the code and go straight to the country's SMS. Any
    other failure (recipient, outage, timeout) is retried once on WhatsApp."""
    if not error_code:
        return False
    raw = str(error_code)
    if raw in WA_SETUP_CODES or raw.endswith("_not_configured"):
        return True
    if raw in ("smsto_wa_http_401", "smsto_wa_http_403"):
        return True  # SMS.to refused our key / account
    if raw.startswith("http_"):
        return raw in ("http_401", "http_403")
    try:
        num = int(raw)
    except ValueError:
        return False
    return num in META_PERMANENT and num not in META_RECIPIENT


def classify_meta_error(code: Optional[int], http_status: Optional[int] = None) -> bool:
    """True when the Meta error is permanent for this message."""
    if code is not None:
        if code in META_PERMANENT:
            return True
        if code in META_TEMPORARY:
            return False
    if http_status is not None:
        if http_status >= 500 or http_status == 429:
            return False
        if 400 <= http_status < 500:
            return True
    return False


def wa_language(locale: str) -> str:
    return (settings.WHATSAPP_TEMPLATE_LANG_EN if (locale or "").lower().startswith("en")
            else settings.WHATSAPP_TEMPLATE_LANG_AR)


class WhatsAppCloudProvider:
    name = "whatsapp_cloud"
    channel = "whatsapp"

    async def can_send(self) -> Optional[bool]:
        """Meta's own word on whether this number may send now (its
        health_status). None when Meta did not say (never blocks a send)."""
        if not self.configured():
            return None
        base = settings.WHATSAPP_GRAPH_BASE_URL.rstrip("/")
        url = (f"{base}/{settings.WHATSAPP_GRAPH_VERSION}/"
               f"{settings.WHATSAPP_PHONE_NUMBER_ID}?fields=health_status")
        try:
            resp = await outbound_http.request(
                "GET", url, idempotent=True, label="whatsapp_health", retries=0, timeout=4.0,
                headers={"Authorization": f"Bearer {settings.WHATSAPP_ACCESS_TOKEN}"})
            data = resp.json() if resp.status_code == 200 else {}
        except Exception:  # noqa: BLE001 - a health probe never blocks a send
            return None
        state = ((data or {}).get("health_status") or {}).get("can_send_message")
        if state == "BLOCKED":
            reasons = [str(e.get("error_code")) for ent in
                       ((data or {}).get("health_status") or {}).get("entities") or []
                       if ent.get("can_send_message") == "BLOCKED"
                       for e in ent.get("errors") or []]
            logger.warning("whatsapp_blocked_by_meta", reasons=",".join(reasons)[:120])
            return False
        return True if state else None

    def configured(self) -> bool:
        # Paused (owner 05-12) until Meta verifies the company account:
        # nothing is sent through Meta while WHATSAPP_META_ENABLED is off.
        return bool(settings.WHATSAPP_META_ENABLED and settings.WHATSAPP_ACCESS_TOKEN
                    and settings.WHATSAPP_PHONE_NUMBER_ID)

    @staticmethod
    def build_payload(to_e164: str, code: str, locale: str) -> dict:
        """Authentication template: code as body param + COPY_CODE button
        param (Meta models the copy-code button as sub_type 'url')."""
        return {
            "messaging_product": "whatsapp",
            "recipient_type": "individual",
            "to": to_e164.lstrip("+"),
            "type": "template",
            "template": {
                "name": settings.WHATSAPP_TEMPLATE_NAME,
                "language": {"code": wa_language(locale)},
                "components": [
                    {"type": "body", "parameters": [{"type": "text", "text": code}]},
                    {"type": "button", "sub_type": "url", "index": "0",
                     "parameters": [{"type": "text", "text": code}]},
                ],
            },
        }

    def _url(self) -> str:
        base = settings.WHATSAPP_GRAPH_BASE_URL.rstrip("/")
        return f"{base}/{settings.WHATSAPP_GRAPH_VERSION}/{settings.WHATSAPP_PHONE_NUMBER_ID}/messages"

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None) -> SendResult:
        if not self.configured():
            return SendResult(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", self._url(), idempotent=False, label="whatsapp",
                headers={"Authorization": f"Bearer {settings.WHATSAPP_ACCESS_TOKEN}"},
                json=self.build_payload(to_e164, code, locale),
            )
        except outbound_http.OutboundError as exc:
            # "unconfirmed" (read timeout) may have been sent: never retried
            # on WhatsApp; the deadline/fallback rules take over.
            return SendResult(ok=False, error_code=f"transport_{exc.kind}",
                              permanent=exc.kind == "unconfirmed")
        try:
            data = resp.json()
        except ValueError:
            data = {}
        if resp.status_code == 200:
            messages = (data or {}).get("messages") or []
            wamid = messages[0].get("id") if messages and isinstance(messages[0], dict) else None
            if wamid:
                logger.info("whatsapp_accepted", to=mask_e164(to_e164))
                return SendResult(ok=True, message_id=str(wamid))
            return SendResult(ok=False, error_code="no_message_id", permanent=False)
        err = (data or {}).get("error") or {}
        code_num = err.get("code")
        try:
            code_num = int(code_num) if code_num is not None else None
        except (TypeError, ValueError):
            code_num = None
        permanent = classify_meta_error(code_num, resp.status_code)
        logger.warning("whatsapp_send_failed", to=mask_e164(to_e164),
                       http=resp.status_code, error_code=code_num, permanent=permanent)
        return SendResult(ok=False, error_code=str(code_num or f"http_{resp.status_code}"),
                          error_title=str(err.get("title") or err.get("message") or "")[:200],
                          permanent=permanent)


def sms_text(code: str, locale: str, app_hash: Optional[str] = None) -> str:
    """The code message (owner, 02-12):

        FYONA ERP
        رمز التحقق 858679 صالح لمدة 5 دقائق.

    One short SMS and nothing else: no app hash line (the owner did not want
    the extra code under it). [app_hash] is accepted and ignored."""
    minutes = max(1, round(settings.AUTH_OTP_TTL_SECONDS / 60))
    if (locale or "").lower().startswith("en"):
        return f"FYONA ERP\nVerification code {code}, valid for {minutes} minutes."
    return f"FYONA ERP\nرمز التحقق {code} صالح لمدة {minutes} دقائق."


QC = "qc:"          # Quick Connect message id
SMSTO_SMS = "sto:"  # SMS.to SMS message id
_SMSTO_SMS_STATUS = {"delivered": "delivered", "sent": "sent", "failed": "failed",
                     "rejected": "failed", "expired": "failed", "undelivered": "failed"}


class SmsToProvider:
    name = "smsto"
    channel = "sms"

    def configured(self) -> bool:
        return bool(settings.SMS_TO_API_KEY)

    @staticmethod
    def build_payload(to_e164: str, code: str, locale: str,
                      callback_url: Optional[str] = None, app_hash: Optional[str] = None) -> dict:
        payload = {"message": sms_text(code, locale, app_hash), "to": to_e164}
        if settings.SMS_SENDER_ID:
            payload["sender_id"] = settings.SMS_SENDER_ID
        if callback_url:
            payload["callback_url"] = callback_url
        return payload

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None,
                        app_hash: Optional[str] = None) -> SendResult:
        if not self.configured():
            return SendResult(ok=False, error_code="not_configured", permanent=True)
        try:
            resp = await outbound_http.request(
                "POST", f"{settings.SMS_TO_BASE_URL.rstrip('/')}/sms/send",
                idempotent=False, label="smsto",
                headers={"Authorization": f"Bearer {settings.SMS_TO_API_KEY}",
                         "Accept": "application/json"},
                json=self.build_payload(to_e164, code, locale, callback_url, app_hash),
            )
        except outbound_http.OutboundError as exc:
            return SendResult(ok=False, error_code=f"transport_{exc.kind}", permanent=True)
        try:
            data = resp.json()
        except ValueError:
            data = {}
        data = data if isinstance(data, dict) else {}
        nested = data.get("data") if isinstance(data.get("data"), dict) else {}
        message_id = (data.get("message_id") or data.get("messageId")
                      or nested.get("message_id") or nested.get("messageId"))
        if 200 <= resp.status_code < 300 and data.get("success", True) is not False and message_id:
            cost = data.get("cost") or data.get("price") or data.get("estimated_cost")
            try:
                cost_f = float(cost) if cost is not None else None
            except (TypeError, ValueError):
                cost_f = None
            logger.info("sms_accepted", to=mask_e164(to_e164))
            return SendResult(ok=True, message_id=f"{SMSTO_SMS}{message_id}", cost_usd=cost_f)
        logger.warning("sms_send_failed", to=mask_e164(to_e164), http=resp.status_code)
        return SendResult(ok=False, error_code=f"http_{resp.status_code}",
                          error_title=str(data.get("message") or "")[:200], permanent=True)

    async def fetch_status(self, message_id: str) -> Optional[tuple[str, Optional[str]]]:
        """SMS.to's own status of the message (its callback may be late or lost)."""
        if not (message_id or "").startswith(SMSTO_SMS) or not self.configured():
            return None
        mid = message_id[len(SMSTO_SMS):]
        try:
            resp = await outbound_http.request(
                "GET", f"{settings.SMS_TO_BASE_URL.rstrip('/')}/message/{mid}",
                idempotent=True, label="smsto_status", retries=0, timeout=5.0,
                headers={"Authorization": f"Bearer {settings.SMS_TO_API_KEY}",
                         "Accept": "application/json"})
        except outbound_http.OutboundError:
            return None
        if resp.status_code != 200:
            return None
        try:
            data = resp.json()
        except ValueError:
            return None
        data = data.get("data") if isinstance(data, dict) and isinstance(data.get("data"), dict) else data
        if not isinstance(data, dict):
            return None
        mapped = _SMSTO_SMS_STATUS.get(str(data.get("status") or "").strip().lower())
        if mapped is None:
            return None
        reason = data.get("failed_reason")
        return mapped, (f"smsto_{str(reason)[:30]}" if mapped == "failed" and reason else None)


class QuickConnectProvider:
    """Quick Connect (quickconnect-ye.com): Yemeni numbers. The API takes the
    national number (771234567), a Bearer key and an Idempotency-Key."""
    name = "quickconnect"
    channel = "sms"

    def configured(self) -> bool:
        return bool(settings.SMS_QUICKCONNECT_API_KEY)

    @staticmethod
    def national(to_e164: str) -> str:
        digits = "".join(ch for ch in to_e164 if ch.isdigit())
        for dial in _qc_dial_codes():
            if digits.startswith(dial):
                return digits[len(dial):]
        return digits

    @staticmethod
    def build_payload(to_e164: str, code: str, locale: str,
                      app_hash: Optional[str] = None) -> dict:
        return {"to": QuickConnectProvider.national(to_e164),
                "body": sms_text(code, locale, app_hash), "channel": "sms"}

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None,
                        app_hash: Optional[str] = None) -> SendResult:
        if not self.configured():
            return SendResult(ok=False, error_code="not_configured", permanent=True)
        import hashlib
        idem = hashlib.sha256(f"fyona-otp:{to_e164}:{code}".encode()).hexdigest()[:40]
        try:
            resp = await outbound_http.request(
                "POST", f"{settings.SMS_QUICKCONNECT_BASE_URL.rstrip('/')}/messages",
                idempotent=False, label="quickconnect",
                headers={"Authorization": f"Bearer {settings.SMS_QUICKCONNECT_API_KEY}",
                         "Content-Type": "application/json", "Idempotency-Key": idem},
                json=self.build_payload(to_e164, code, locale, app_hash),
            )
        except outbound_http.OutboundError as exc:
            return SendResult(ok=False, error_code=f"transport_{exc.kind}", permanent=True)
        try:
            data = resp.json()
        except ValueError:
            data = {}
        data = data if isinstance(data, dict) else {}
        message_id = _qc_message_id(data)
        # Quick Connect answers 201 {"success": true, "data": {"id": …}}; a 2xx
        # that does not say success=false means the message was queued.
        if 200 <= resp.status_code < 300 and data.get("success", True) is not False:
            message_id = f"{QC}{message_id}" if message_id else f"qc-{idem}"
            logger.info("sms_accepted", provider="quickconnect", to=mask_e164(to_e164))
            return SendResult(ok=True, message_id=str(message_id))
        logger.warning("sms_send_failed", provider="quickconnect",
                       to=mask_e164(to_e164), http=resp.status_code)
        return SendResult(ok=False, error_code=f"qc_http_{resp.status_code}",
                          error_title=str(data.get("error") or data.get("message") or "")[:200],
                          permanent=True)


_QC_STATUS = {"sent": "sent", "delivered": "delivered", "read": "delivered",
              "failed": "failed", "error": "failed", "rejected": "failed",
              "refunded": "failed", "blocked": "failed"}


async def quickconnect_status(message_id: str) -> Optional[tuple[str, Optional[str]]]:
    """Quick Connect's status (GET /messages/{id}); its webhook route is not
    live on their API (404, 04-12), so this read is the follow-up. Yemeni
    SMS normally ends at «sent»: never taken as «delivered»."""
    if not (message_id or "").startswith(QC) or not settings.SMS_QUICKCONNECT_API_KEY:
        return None
    try:
        resp = await outbound_http.request(
            "GET", f"{settings.SMS_QUICKCONNECT_BASE_URL.rstrip('/')}/messages/"
                   f"{message_id[len(QC):]}",
            idempotent=True, label="quickconnect_status", retries=0, timeout=5.0,
            headers={"Authorization": f"Bearer {settings.SMS_QUICKCONNECT_API_KEY}"})
    except outbound_http.OutboundError:
        return None
    if resp.status_code != 200:
        return None
    try:
        data = resp.json()
    except ValueError:
        return None
    msg = data.get("message") if isinstance(data, dict) else None
    msg = msg if isinstance(msg, dict) else (data.get("data") if isinstance(data, dict) else None)
    if not isinstance(msg, dict):
        return None
    if msg.get("delivered_at"):
        return "delivered", None
    mapped = _QC_STATUS.get(str(msg.get("status") or "").strip().lower())
    if mapped is None:
        return None
    return mapped, ("qc_failed" if mapped == "failed" else None)


def _qc_message_id(data: dict) -> Optional[str]:
    """The message id wherever Quick Connect puts it (top level, data, data[0], message)."""
    for box in (data, data.get("data"), data.get("message")):
        if isinstance(box, list):
            box = box[0] if box and isinstance(box[0], dict) else None
        if isinstance(box, dict):
            mid = box.get("message_id") or box.get("id")
            if mid:
                return str(mid)
    return None


def _qc_dial_codes() -> tuple[str, ...]:
    return tuple(c.strip().lstrip("+") for c in
                 (settings.SMS_QUICKCONNECT_DIAL_CODES or "").split(",") if c.strip())


# ── Country routing (owner, 04-12): ONE table, kept on the server ──
#
#   country        WhatsApp                SMS
#   +966 Saudi     SMS.to Verify API       Tawked only
#   +967 Yemen     SMS.to Verify API       Quick Connect only
#   +963 Syria     SMS.to Verify API       MsgPlus only
#   everyone else  SMS.to Verify API       SMS.to international
#
# The country comes from the E.164 number. A country's SMS is never sent
# by another provider: when it is not set up yet (Tawked awaiting approval)
# the SMS step answers «not configured» instead of using a substitute.
SAUDI, YEMEN, SYRIA, WORLD = "saudi", "yemen", "syria", "world"


def sms_route(to_e164: str) -> str:
    """Which SMS provider serves this number."""
    if regional.matches(to_e164, settings.TAWKED_DIAL_CODES):
        return SAUDI
    if regional.matches(to_e164, settings.MSGPLUS_DIAL_CODES):
        return SYRIA
    if any(regional.digits(to_e164).startswith(d) for d in _qc_dial_codes()):
        return YEMEN
    return WORLD


def routing_table() -> dict:
    """The live table (for the admin / report): country → providers + ready."""
    sms = SmsRouter()
    wa = regional.SmsToVerifyWhatsApp()
    return {
        name: {"whatsapp": wa.name, "whatsapp_ready": wa.configured(),
               "sms": sms.by_route[name].name if hasattr(sms.by_route[name], "name") else name,
               "sms_ready": sms.by_route[name].configured()}
        for name in (SAUDI, YEMEN, SYRIA, WORLD)
    }


def route_for(to_e164: str) -> dict:
    """Which providers would carry a code to this number, and whether each is
    set up. Reads settings only: never contacts a provider."""
    wa = resolve(get("whatsapp"), to_e164)
    sms = resolve(get("sms"), to_e164)
    return {
        "sms_route": sms_route(to_e164),
        "whatsapp": getattr(wa, "name", None), "whatsapp_ready": bool(wa and wa.configured()),
        "sms": getattr(sms, "name", None), "sms_ready": bool(sms and sms.configured()),
    }


class SmsRouter:
    """The single "sms" provider the engine sees: the country's SMS provider
    from the table above, nothing else."""
    name = "sms_router"
    channel = "sms"

    def __init__(self, local=None, world=None, saudi=None, syria=None):
        self.local = local or QuickConnectProvider()
        self.world = world or SmsToProvider()
        self.saudi = saudi or regional.TawkedVerifySms()
        self.syria = syria or regional.MsgPlusProvider()
        self.by_route = {SAUDI: self.saudi, YEMEN: self.local, SYRIA: self.syria,
                         WORLD: self.world}

    def configured(self) -> bool:
        return any(p.configured() for p in (self.local, self.world, self.saudi, self.syria))

    def routes_local(self, to_e164: str) -> bool:
        return sms_route(to_e164) == YEMEN

    def route(self, to_e164: str):
        """(provider, may fall back) — never falls back to another provider."""
        return self.by_route[sms_route(to_e164)], False

    def for_number(self, to_e164: str):
        return self.route(to_e164)[0]

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None,
                        app_hash: Optional[str] = None) -> SendResult:
        extra = {"app_hash": app_hash} if app_hash else {}
        provider = self.for_number(to_e164)
        if not provider.configured():
            logger.warning("sms_route_not_ready", route=sms_route(to_e164),
                           to=mask_e164(to_e164))
            return SendResult(ok=False, error_code=f"{sms_route(to_e164)}_sms_not_configured",
                              permanent=True)
        if provider is self.world:
            return await self.world.send_code(to_e164=to_e164, code=code, locale=locale,
                                              callback_url=callback_url, **extra)
        return await provider.send_code(to_e164=to_e164, code=code, locale=locale, **extra)

    async def fetch_status(self, message_id: str) -> Optional[tuple[str, Optional[str]]]:
        """The SMS provider's own status, by the message id's prefix (each
        message stays tied to the provider that sent it)."""
        mid = message_id or ""
        if mid.startswith(regional.MSGPLUS):
            return await self.syria.fetch_status(mid)
        if mid.startswith(regional.TAWKED_VERIFY):
            return await regional.tawked_sms_status(mid)
        if mid.startswith(QC):
            return await quickconnect_status(mid)
        if mid.startswith(SMSTO_SMS):
            return await self.world.fetch_status(mid)
        return None

    def polls(self, message_id: Optional[str]) -> bool:
        return bool(message_id) and message_id.startswith(
            (regional.MSGPLUS, regional.TAWKED_VERIFY, QC, SMSTO_SMS))

    def reports_delivery(self, message_id: Optional[str]) -> bool:
        """Only SMS.to can still turn «sent» into «delivered» later; the
        others end at «sent» (no handset receipt from their networks)."""
        return bool(message_id) and message_id.startswith(SMSTO_SMS)

    async def check_external(self, message_id: Optional[str], code: str) -> Optional[bool]:
        """A code made by the provider itself (Tawked Verify)."""
        if message_id and message_id.startswith(regional.TAWKED_VERIFY):
            return await self.saudi.check(message_id, code)
        return None


class WhatsAppRouter:
    """The single "whatsapp" provider: SMS.to Verify API for every country
    (not Meta direct, not Tawked, not MsgPlus — owner, 04-12)."""
    name = "whatsapp_router"
    channel = "whatsapp"

    def __init__(self, smsto=None):
        self.smsto = smsto or regional.SmsToVerifyWhatsApp()

    def for_number(self, to_e164: str):
        return self.smsto

    def configured(self) -> bool:
        return self.smsto.configured()

    async def send_code(self, *, to_e164: str, code: str, locale: str,
                        callback_url: Optional[str] = None) -> SendResult:
        return await self.smsto.send_code(to_e164=to_e164, code=code, locale=locale)

    async def check_external(self, message_id: Optional[str], code: str):
        """A WhatsApp code SMS.to made itself: SMS.to confirms it (or says
        its time is over: regional.SMSTO_EXPIRED)."""
        if (message_id and message_id.startswith(regional.SMSTO_VERIFY)
                and self.smsto.makes_own_code()):
            return await self.smsto.check(message_id, code)
        return None


def resolve(provider, to_e164: Optional[str]):
    """The concrete provider for this number (routers pick one)."""
    pick = getattr(provider, "for_number", None)
    return pick(to_e164 or "") if pick is not None else provider


# Meta's health answer, kept a few minutes (one probe, not one per code).
_WA_HEALTH_TTL = 300.0
_wa_health: dict = {"at": None, "ok": None}


async def whatsapp_blocked(provider) -> bool:
    """True only when Meta said the WhatsApp account cannot send now."""
    probe = getattr(provider, "can_send", None)
    if probe is None:
        return False
    import time
    now = time.monotonic()
    at = _wa_health["at"]
    if at is None or now - at > _WA_HEALTH_TTL:
        _wa_health["ok"] = await probe()
        _wa_health["at"] = now
    return _wa_health["ok"] is False


def reset_whatsapp_health() -> None:
    _wa_health["at"] = None
    _wa_health["ok"] = None


# ── Registry ──
_REGISTRY: dict[str, MessageProvider] = {}


def register(provider: MessageProvider) -> None:
    _REGISTRY[provider.channel] = provider


def get(channel: str) -> Optional[MessageProvider]:
    return _REGISTRY.get(channel)


def reset_defaults() -> None:
    reset_whatsapp_health()
    _REGISTRY.clear()
    register(WhatsAppRouter())
    register(SmsRouter())


reset_defaults()
