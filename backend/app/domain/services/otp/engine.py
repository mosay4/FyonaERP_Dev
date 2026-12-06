"""Persisted OTP state machine: one code, a cycle of delivery steps.

Delivery cycle (owner, 05-12). Every send is one STEP: one row in
``otp_deliveries`` (unique on challenge_id + step), one provider call::

    signup / phone_change / password_reset / account_verify
        1 WhatsApp ─fail─▶ 2 WhatsApp ─fail─▶ 3 country SMS ─fail─▶ 4 WhatsApp ─fail─▶ failed
    new_device (no trusted device, or after the device wait / "send to my phone")
        1 WhatsApp ─fail─▶ 2 WhatsApp ─fail─▶ 3 country SMS ─fail─▶ 1 WhatsApp … (cycle)
        bounded by the TTL, MAX_SENDS per code and the caps.

* A WhatsApp step fails on any send error, a failed/rejected status, or no
  delivered/read by the deadline (40 s; the provider's status is read at
  15 s, 25 s and at the deadline). An SMS step fails on a send error, a
  failed status, or no final status by its deadline (60 s; reads at 10 s,
  30 s and the deadline). The next step starts only once the previous one
  is finished: never two sends in flight.
* Stop at once — nothing more is sent — when any delivery of the current
  code is delivered/read, or the code is verified / expired / locked /
  denied.
* WhatsApp setup errors (template / token / account / not configured /
  budget) skip every WhatsApp step of that code: straight to SMS. A country
  SMS provider that is not set up is skipped (logged + alerted as
  ``otp_sms_provider_not_configured``) and the cycle goes on on WhatsApp.
* One code per challenge for the whole cycle; a user resend makes a new code
  and restarts at step 1 (the old code dies).
* new_device with a trusted device: push + in-app code first; not approved
  within DEVICE_WAIT_SECONDS → the cycle above starts by itself (same code).

Challenge statuses (``otp_challenges.status``): queued (next step about to
be sent) · sent (WhatsApp step in flight) · fallback_sms (SMS step in
flight) · delivered|read · failed (cycle over / denied) · verified · expired
· locked.

Codes: 6 digits, HMAC-SHA256 bound to the challenge id, single use, TTL
5 min, 5 wrong attempts → locked. Resend cool-downs 30/60/120 s, max 3
resends; caps per phone / IP / device / account (hour + day) count every
real send. All transitions are persisted; the worker resumes due actions
after a restart (``next_action_at`` + the step row's status).
"""

from __future__ import annotations

import asyncio
import time
from datetime import datetime, timedelta, timezone
from typing import Any, Callable, Iterable, Optional
from uuid import UUID, uuid4

from sqlalchemy import func, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.logging import get_logger
from app.domain.entities.auth2_entities import OtpChallenge, OtpDelivery, OtpEvent

from . import costs, limits, providers
from .secrets_box import (
    code_hmac,
    code_matches,
    decrypt,
    decrypt_json,
    encrypt,
    encrypt_json,
    mask_e164,
    new_code,
    phone_hash,
    sign_token,
)

logger = get_logger("otp_engine")

PURPOSES = frozenset({"signup", "phone_change", "new_device", "password_reset",
                      "account_verify", "password_change", "business_reset"})
# Codes a trusted (primary) device can show. business_reset (owner 06-12): a
# secondary device resets the Business account with the primary's code — or
# asks for it by WhatsApp itself (never sent to the phone automatically).
DEVICE_CHANNEL_PURPOSES = frozenset({"new_device", "password_change", "business_reset"})
# Codes shown on the account's own trusted device only (never a paid message):
# password_change = a secondary device changes the password with a code the
# PRIMARY device shows (owner 06-12).
DEVICE_ONLY_PURPOSES = frozenset({"password_change"})
# Fixed plan (WhatsApp, WhatsApp, SMS, WhatsApp, then stop).
SMS_PURPOSES = frozenset({"signup", "phone_change", "password_reset", "account_verify",
                          "business_reset"})
# Purposes that may get an SMS at all (new_device: inside its repeating cycle).
REQUESTED_SMS_PURPOSES = SMS_PURPOSES | {"new_device"}
CHANNELS = frozenset({"whatsapp", "sms", "device"})
TERMINAL = frozenset({"verified", "expired", "locked"})
DELIVERED = frozenset({"delivered", "read"})
_WA_RANK = {"accepted": 1, "sent": 2, "delivered": 3, "read": 4}

WA, SMS = "whatsapp", "sms"
PLAN_FIXED = (WA, WA, SMS, WA)
PLAN_CYCLE = (WA, WA, SMS)
# Real sends per code (skipped steps do not count).
MAX_SENDS = 6
SMS_DEADLINE_SECONDS = 60
DEVICE_WAIT_SECONDS = 60
# Reasons a cycle stopped (status "failed"): the user is offered "resend".
CYCLE_STOP_REASONS = frozenset({"all_steps_failed", "max_sends", "rate_limited",
                                "no_channel"})
# Step outcomes (otp_deliveries.result).
RESULTS = ("delivered", "sent_no_receipt", "failed", "unknown")

MESSAGES = {
    "otp_rate_limited": ("تجاوزت عدد المحاولات المسموح. حاول لاحقاً",
                         "Too many attempts. Please try again later."),
    "otp_cooldown": ("انتظر قليلاً قبل طلب رمز جديد", "Please wait before requesting a new code."),
    "otp_resend_limit": ("تجاوزت عدد مرات إعادة الإرسال", "Resend limit reached."),
    "otp_unavailable": ("خدمة إرسال الرموز غير متاحة حالياً. حاول لاحقاً",
                        "Code delivery is unavailable right now. Please try later."),
    "otp_delivery_failed": ("تعذّر إيصال الرمز عبر واتساب والرسائل النصية. اطلب رمزاً جديداً",
                            "We could not deliver the code by WhatsApp or SMS. "
                            "Request a new code."),
    "otp_not_found": ("طلب التحقق غير موجود", "Verification request not found."),
    "otp_expired": ("انتهت صلاحية الرمز. اطلب رمزاً جديداً", "The code expired. Request a new one."),
    "otp_provider_expired": ("انتهت صلاحية رمز واتساب. اضغط «إعادة الإرسال» ليصلك رمز جديد",
                             "The WhatsApp code expired. Tap «Resend» for a new one."),
    "otp_locked": ("تم قفل الرمز بعد محاولات خاطئة كثيرة. اطلب رمزاً جديداً",
                   "Too many wrong codes. Request a new one."),
    "otp_invalid_code": ("رمز التحقق غير صحيح", "Incorrect code."),
    "otp_already_used": ("تم استخدام هذا الرمز بالفعل", "This code was already used."),
    "otp_denied": ("تم رفض محاولة تسجيل الدخول من الجهاز الرئيسي",
                   "The sign-in attempt was denied on the primary device."),
    "sms_not_allowed": ("الإرسال عبر رسالة SMS غير متاح لهذا الطلب الآن",
                        "SMS is not available for this request right now."),
    "channel_not_allowed": ("طريقة الإرسال غير متاحة لهذا الطلب",
                            "This delivery method is not available for this request."),
    "idempotency_conflict": ("مفتاح الطلب مستخدم لطلب آخر",
                             "The idempotency key belongs to another request."),
}


class OtpError(Exception):
    def __init__(self, code: str, status: int = 400, retry_after: Optional[int] = None,
                 extra: Optional[dict] = None):
        self.code = code
        self.status = status
        self.retry_after = retry_after
        self.extra = extra or {}
        super().__init__(code)

    def detail(self) -> dict:
        ar, en = MESSAGES.get(self.code, (self.code, self.code))
        d = {"code": self.code, "message_ar": ar, "message_en": en}
        if self.retry_after is not None:
            d["retry_after"] = int(self.retry_after)
        d.update(self.extra)
        return d


# ── Injection points (tests) ──
def utcnow() -> datetime:
    return datetime.now(timezone.utc)


session_factory: Optional[Callable[[], Any]] = None
kick_enabled = True
_tasks: set = set()
# Ops alert sink (title, detail). None = Telegram (never raises); tests swap it.
alert_hook: Optional[Callable[[str, str], Any]] = None
ALERT_EVERY_SECONDS = 900.0
_alerted: dict[str, float] = {}


def _factory():
    if session_factory is not None:
        return session_factory()
    from app.core.database import async_session_factory
    return async_session_factory()


def _aw(dt: Optional[datetime]) -> Optional[datetime]:
    if dt is not None and dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt


def _pair(raw: str, default: tuple[int, int]) -> tuple[int, int]:
    try:
        a, b = (int(x) for x in str(raw).split(","))
        return a, b
    except (ValueError, TypeError):
        return default


def cooldowns() -> list[int]:
    try:
        vals = [int(x) for x in settings.AUTH_OTP_RESEND_COOLDOWNS.split(",") if x.strip()]
        return vals or [30, 60, 120]
    except ValueError:
        return [30, 60, 120]


def webhook_receipts_enabled() -> bool:
    # Only the explicit secret of the Meta app the WABA is subscribed to.
    return bool(settings.META_WEBHOOK_APP_SECRET)


# Last time a correctly signed WhatsApp status receipt reached us (process
# memory only). Reported by the admin metrics; the cycle no longer needs it.
_last_receipt_at: Optional[datetime] = None
RECEIPT_HEALTH_WINDOW = timedelta(hours=6)


def note_receipt(now: Optional[datetime] = None) -> None:
    global _last_receipt_at
    _last_receipt_at = now or utcnow()


def receipts_recently_seen(now: datetime) -> bool:
    return _last_receipt_at is not None and now - _last_receipt_at <= RECEIPT_HEALTH_WINDOW


def auto_fallback_active() -> bool:
    """Automatic SMS inside the cycle (owner 05-12: no receipt proof needed:
    the provider's status is read at the deadline)."""
    return bool(settings.AUTH_OTP_AUTO_SMS_FALLBACK)


async def _event(db: AsyncSession, ch_id, kind: str, channel: Optional[str] = None,
                 detail: Optional[str] = None) -> None:
    db.add(OtpEvent(challenge_id=ch_id, kind=kind, channel=channel,
                    detail=(detail or None) and str(detail)[:200]))


def _wipe(ch: OtpChallenge) -> None:
    ch.code_enc = None
    ch.target_enc = None
    ch.next_action_at = None


def _expire_if_due(ch: OtpChallenge, now: datetime) -> bool:
    if ch.status not in TERMINAL and _aw(ch.expires_at) <= now:
        ch.status = "expired"
        _wipe(ch)
        ch.payload_enc = None
        return True
    return False


def _alert(key: str, title: str, detail: str) -> None:
    """Ops alert, at most once per ALERT_EVERY_SECONDS per key; never raises."""
    t = time.monotonic()
    last = _alerted.get(key)
    if last is not None and t - last < ALERT_EVERY_SECONDS:
        return
    _alerted[key] = t
    try:
        if alert_hook is not None:
            alert_hook(title, detail)
            return
        loop = asyncio.get_running_loop()
    except Exception:  # noqa: BLE001 - an alert never breaks the flow
        return
    from app.core.telegram_alert import send_alert

    task = loop.create_task(send_alert(title, detail, component="otp"))
    _tasks.add(task)
    task.add_done_callback(_tasks.discard)


# ── Plan ──
def plan_channel(purpose: str, pos: int) -> Optional[str]:
    """Channel of plan position [pos] (1-based) or None when the plan ends."""
    if pos < 1:
        return None
    if purpose == "new_device":
        return PLAN_CYCLE[(pos - 1) % len(PLAN_CYCLE)]
    return PLAN_FIXED[pos - 1] if pos <= len(PLAN_FIXED) else None


def _concrete(channel: str, phone: Optional[str]):
    return providers.resolve(providers.get(channel), phone)


def _ready(channel: str, phone: Optional[str]) -> bool:
    p = _concrete(channel, phone)
    return bool(p is not None and phone and p.configured())


def _sms_route(phone: Optional[str]) -> str:
    try:
        return providers.sms_route(phone or "")
    except Exception:  # noqa: BLE001
        return "unknown"


def plan_preview(phone_e164: str, purpose: str = "signup", *,
                 wa_ready: Optional[bool] = None, sms_ready: Optional[bool] = None,
                 max_steps: int = 12) -> list[dict]:
    """The step sequence a code to this number would follow if EVERY send
    failed (worst case), with the providers the routers pick. Reads settings
    only: never contacts a provider, never touches the database."""
    wa = _concrete(WA, phone_e164)
    sms = _concrete(SMS, phone_e164)
    wa_ok = bool(wa and wa.configured()) if wa_ready is None else wa_ready
    sms_ok = bool(sms and sms.configured()) if sms_ready is None else sms_ready
    out: list[dict] = []
    sends = 0
    skipped_run = 0
    pos = 0
    while len(out) < max_steps:
        pos += 1
        chan = plan_channel(purpose, pos)
        if chan is None:
            out.append({"pos": pos, "action": "stop", "reason": "all_steps_failed"})
            break
        if sends >= MAX_SENDS:
            out.append({"pos": pos, "action": "stop", "reason": "max_sends"})
            break
        ok = wa_ok if chan == WA else sms_ok
        prov = wa if chan == WA else sms
        if not ok:
            out.append({"pos": pos, "channel": chan, "provider": getattr(prov, "name", None),
                        "action": "skip",
                        "reason": "whatsapp_setup" if chan == WA
                        else "otp_sms_provider_not_configured"})
            skipped_run += 1
            if skipped_run >= len(PLAN_CYCLE):
                out.append({"pos": pos, "action": "stop", "reason": "no_channel"})
                break
            continue
        skipped_run = 0
        sends += 1
        out.append({"pos": pos, "channel": chan, "provider": getattr(prov, "name", None),
                    "action": "send", "send_no": sends,
                    "deadline_s": settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS
                    if chan == WA else SMS_DEADLINE_SECONDS})
    return out


# ── Limits (owner 05-12 c: requests and paid messages are separate) ──
def _who(ch=None, *, phone_h=None, ip=None, device_id=None, user_id=None) -> limits.Who:
    if ch is not None:
        return limits.Who(ch.phone_hash, ch.ip, ch.device_id, ch.user_id)
    return limits.Who(phone_h, ip, device_id, user_id)


async def _requests_ok(db: AsyncSession, who: limits.Who, now: datetime) -> None:
    """A code the USER asks for (new code / resend / "send SMS")."""
    try:
        await limits.check_request(db, who, now)
    except limits.LimitHit as hit:
        logger.warning("otp_request_limited", scope=hit.scope)
        raise OtpError("otp_rate_limited", 429, retry_after=hit.retry_after) from None


async def _paid_ok(db: AsyncSession, who: limits.Who, now: datetime) -> None:
    """Room for one more paid message (WhatsApp or SMS)."""
    hit = await limits.paid_room(db, who, now)
    if hit is not None:
        logger.warning("otp_paid_limited", scope=hit.scope)
        raise OtpError("otp_rate_limited", 429, retry_after=hit.retry_after)


async def _budget_ok(db: AsyncSession, channel: str, country: Optional[str],
                     provider: Optional[str], now: datetime) -> bool:
    """Channel / global / provider budgets. A full budget closes only its
    own channel or provider; the admin hears about it once a day."""
    scope = await costs.check(db, channel, country, now, provider)
    if scope is None:
        return True
    logger.warning("otp_budget_reached", scope=scope)
    if await costs.once_today(db, f"budget_full:{scope}", now):
        _alert(f"budget_full:{scope}", "otp_budget_reached",
               f"OTP budget «{scope}» is full for today: its messages are skipped, "
               "the other channel carries on.")
    return False


async def _budget_warnings(db: AsyncSession, channel: str, provider: Optional[str],
                           now: datetime) -> None:
    try:
        crossed = await costs.crossed_warning(db, channel, provider, now)
    except Exception as exc:  # noqa: BLE001 - a warning never breaks a send
        logger.warning("otp_budget_warning_failed", error=type(exc).__name__)
        return
    for scope, used, limit in crossed:
        logger.warning("otp_budget_near", scope=scope, spent=used, limit=limit)
        _alert(f"budget_near:{scope}", "otp_budget_near_limit",
               f"OTP budget «{scope}»: ${used} of ${limit} used today.")


async def _sms_usable(db: AsyncSession, who: limits.Who, phone: Optional[str],
                      country: Optional[str], now: datetime) -> bool:
    """The country's SMS provider is configured, the SMS limits of this
    number / account / device / IP have room, and its budgets too."""
    if not _ready(SMS, phone):
        return False
    if await limits.paid_room(db, who, now, sms_only=True) is not None:
        return False
    p = _concrete(SMS, phone)
    return await _budget_ok(db, SMS, country, getattr(p, "name", None), now)


def _new_delivery(ch: OtpChallenge, channel: str, phone: Optional[str] = None,
                  now: Optional[datetime] = None) -> OtpDelivery:
    if channel == "device":
        name = "fyona_device"
    else:
        p = _concrete(channel, phone if phone is not None else decrypt(ch.target_enc))
        name = getattr(p, "name", None) or channel
    d = OtpDelivery(
        id=uuid4(), challenge_id=ch.id, channel=channel, provider=str(name)[:30],
        status="queued", cost_usd=0, purpose=ch.purpose, phone_hash=ch.phone_hash,
        ip=ch.ip, device_id=ch.device_id, user_id=ch.user_id, country=ch.country,
    )
    if now is not None:
        d.created_at = now
    return d


def _add_step_row(db: AsyncSession, ch: OtpChallenge, pos: int, channel: str,
                  phone: Optional[str], now: datetime) -> OtpDelivery:
    """The next step's row (caller holds the claim on ch.step_no)."""
    ch.step_no = (ch.step_no or 0) + 1
    d = _new_delivery(ch, channel, phone, now)
    d.step = ch.step_no
    d.cycle = ch.resend_count or 0
    d.cycle_step = pos
    db.add(d)
    ch.cycle_pos = pos
    ch.current_delivery_id = d.id
    ch.channel = channel
    ch.status = "queued"
    ch.next_action_at = now
    ch.delivery_deadline_at = None
    return d


def _first_position(ch: OtpChallenge, phone: Optional[str], *, wa_ok: bool,
                    sms_ok: bool) -> Optional[tuple[int, str]]:
    """First sendable position of a fresh cycle (setup-broken channels skipped)."""
    pos = 0
    for _ in range(len(PLAN_FIXED) + 1):
        pos += 1
        chan = plan_channel(ch.purpose, pos)
        if chan is None:
            return None
        if (chan == WA and wa_ok) or (chan == SMS and sms_ok):
            return pos, chan
    return None


async def _wa_usable(db: AsyncSession, phone: Optional[str], country: Optional[str],
                     now: datetime) -> tuple[bool, Optional[str]]:
    """(usable, setup error code) — not configured / over budget."""
    p = _concrete(WA, phone)
    if p is None or not phone:
        return False, "not_configured"
    if not p.configured():
        return False, getattr(p, "unconfigured_code", "not_configured")
    if not await _budget_ok(db, WA, country, getattr(p, "name", None), now):
        return False, "budget_exceeded"
    return True, None


def _note_sms_not_configured(phone: Optional[str]) -> None:
    route = _sms_route(phone)
    logger.warning("otp_sms_provider_not_configured", route=route, to=mask_e164(phone))
    _alert(f"sms_not_configured:{route}", "otp_sms_provider_not_configured",
           f"OTP SMS route «{route}» is not configured: the code continues on WhatsApp.")


# ── One live session per request (owner 05-12 c) ──
def _same_kind(ch: OtpChallenge, channel: str) -> bool:
    on_device = ch.channel == "device"
    return on_device if channel == "device" else (
        not on_device and not (ch.context or {}).get("device_first"))


async def _live_twin(db: AsyncSession, *, purpose: str, channel: str, phone_h: Optional[str],
                     user_id: Optional[UUID], device_id: Optional[str],
                     payload: Optional[dict], context: Optional[dict],
                     now: datetime) -> Optional[OtpChallenge]:
    """A live challenge for exactly the same request whose code is still on
    its way or already arrived: asking again must not send (and pay) again."""
    if not phone_h:
        return None
    rows = (await db.execute(select(OtpChallenge).where(
        OtpChallenge.purpose == purpose, OtpChallenge.phone_hash == phone_h,
        OtpChallenge.status.not_in(tuple(TERMINAL) + ("failed",)),
        OtpChallenge.expires_at > now,
    ).order_by(OtpChallenge.created_at.desc()).limit(5))).scalars().all()
    for ch in rows:
        if (ch.user_id != user_id or ch.device_id != device_id
                or ch.status_reason == "denied" or not _same_kind(ch, channel)):
            continue
        stored_ctx = {k: v for k, v in (ch.context or {}).items() if k != "sms_hash"}
        if stored_ctx != (context or {}):
            continue
        if (decrypt_json(ch.payload_enc) if ch.payload_enc else None) != payload:
            continue
        return ch
    return None


async def _supersede_older(db: AsyncSession, *, purpose: str, phone_h: Optional[str],
                           user_id: Optional[UUID], device_id: Optional[str],
                           now: datetime) -> None:
    """A new code for the same number + purpose from the same device/account:
    older live sessions end now (their codes die, their steps stop), so there
    is never more than one live verification to pay for or to accept."""
    if not phone_h:
        return
    rows = (await db.execute(select(OtpChallenge).where(
        OtpChallenge.purpose == purpose, OtpChallenge.phone_hash == phone_h,
        OtpChallenge.status.not_in(tuple(TERMINAL))))).scalars().all()
    for old in rows:
        if old.user_id != user_id or old.device_id != device_id:
            continue
        await _supersede_current(db, old, now)
        old.status = "expired"
        old.status_reason = "superseded"
        old.next_action_at = None
        old.delivery_deadline_at = None
        _wipe(old)
        old.payload_enc = None
        await _event(db, old.id, "superseded", old.channel)


# ── Public API ──
async def start(
    db: AsyncSession,
    *,
    purpose: str,
    phone_e164: Optional[str],
    channel: str = "whatsapp",
    locale: str = "ar",
    user_id: Optional[UUID] = None,
    ip: Optional[str] = None,
    device_id: Optional[str] = None,
    idempotency_key: Optional[str] = None,
    payload: Optional[dict] = None,
    context: Optional[dict] = None,
    country: Optional[str] = None,
    sms_hash: Optional[str] = None,
) -> OtpChallenge:
    if purpose not in PURPOSES or channel not in CHANNELS:
        raise OtpError("channel_not_allowed")
    if channel == "sms":
        # A challenge always starts on WhatsApp (or the device channel).
        raise OtpError("sms_not_allowed")
    if channel == "device" and purpose not in DEVICE_CHANNEL_PURPOSES:
        raise OtpError("channel_not_allowed")
    if purpose in DEVICE_ONLY_PURPOSES and channel != "device":
        raise OtpError("channel_not_allowed")
    now = utcnow()
    ph = phone_hash(phone_e164)
    if idempotency_key:
        existing = (await db.execute(select(OtpChallenge).where(
            OtpChallenge.idempotency_key == idempotency_key))).scalar_one_or_none()
        if existing is not None:
            if existing.purpose != purpose or existing.phone_hash != ph or (
                    existing.user_id is not None and user_id is not None
                    and existing.user_id != user_id):
                raise OtpError("idempotency_conflict", 409)
            return existing
    who = _who(phone_h=ph, ip=ip, device_id=device_id, user_id=user_id)
    same = await _live_twin(db, purpose=purpose, channel=channel, phone_h=ph,
                            user_id=user_id, device_id=device_id, payload=payload,
                            context=context, now=now)
    if same is not None:
        # The same request again (double tap, client retry, app restart):
        # the code already on its way is reused, nothing is sent again.
        await _event(db, same.id, "duplicate_request", same.channel)
        await db.flush()
        return same
    await _requests_ok(db, who, now)
    wa_ok, wa_err = True, None
    first: Optional[tuple[int, str]] = None
    if channel == "whatsapp":
        await _paid_ok(db, who, now)
        wa_ok, wa_err = await _wa_usable(db, phone_e164, country, now)
        sms_ok = await _sms_usable(db, who, phone_e164, country, now)
        first = _first_position(_Plan(purpose), phone_e164, wa_ok=wa_ok, sms_ok=sms_ok)
        if first is None:
            raise OtpError("otp_unavailable", 503)
    await _supersede_older(db, purpose=purpose, phone_h=ph, user_id=user_id,
                           device_id=device_id, now=now)
    ch_id = uuid4()
    code = new_code()
    ch = OtpChallenge(
        id=ch_id, purpose=purpose, user_id=user_id, phone_hash=ph,
        target_enc=encrypt(phone_e164) if phone_e164 else None,
        country=(country or None), locale=("en" if (locale or "").lower().startswith("en") else "ar"),
        code_hmac=code_hmac(str(ch_id), code), code_enc=encrypt(code),
        attempts=0, max_attempts=settings.AUTH_OTP_MAX_ATTEMPTS,
        status="queued", channel=channel, resend_count=0, step_no=0, cycle_pos=0,
        wa_skip=not wa_ok, wa_error_code=(wa_err[:40] if wa_err else None),
        next_action_at=now, expires_at=now + timedelta(seconds=settings.AUTH_OTP_TTL_SECONDS),
        idempotency_key=idempotency_key or None, ip=ip, device_id=device_id,
        payload_enc=encrypt_json(payload) if payload is not None else None,
        context=({**(context or {}), "sms_hash": sms_hash} if sms_hash else (context or None)),
        created_at=now, updated_at=now,
    )
    db.add(ch)
    await db.flush()
    if channel == "device":
        d = _new_delivery(ch, "device", phone_e164, now)
        db.add(d)
        ch.current_delivery_id = d.id
    else:
        _add_step_row(db, ch, first[0], first[1], phone_e164, now)
    await _event(db, ch.id, "created", channel, purpose)
    if wa_err:
        await _event(db, ch.id, "wa_setup_error", WA, wa_err)
    try:
        await db.flush()
    except IntegrityError:
        # Concurrent request with the same idempotency key won the insert.
        await db.rollback()
        existing = (await db.execute(select(OtpChallenge).where(
            OtpChallenge.idempotency_key == idempotency_key))).scalar_one_or_none()
        if existing is None:
            raise
        return existing
    logger.info("otp_started", purpose=purpose, channel=channel, to=mask_e164(phone_e164))
    return ch


class _Plan:
    """Minimal stand-in carrying a purpose for _first_position."""

    def __init__(self, purpose: str):
        self.purpose = purpose


def _sms_possible() -> bool:
    p = providers.get("sms")
    return bool(p and p.configured())


async def get(db: AsyncSession, challenge_id, *, lock: bool = False) -> Optional[OtpChallenge]:
    try:
        cid = UUID(str(challenge_id))
    except (ValueError, TypeError):
        return None
    q = select(OtpChallenge).where(OtpChallenge.id == cid)
    if lock and db.get_bind().dialect.name == "postgresql":
        q = q.with_for_update()
    return (await db.execute(q)).scalar_one_or_none()


def resend_after(ch: OtpChallenge, now: datetime) -> int:
    if ch.status in TERMINAL:
        return 0
    cds = cooldowns()
    cd = cds[min(ch.resend_count, len(cds) - 1)]
    base = _aw(ch.last_sent_at) or _aw(ch.created_at) or now
    return max(int((base + timedelta(seconds=cd) - now).total_seconds() + 0.999), 0)


async def _cycle_sends(db: AsyncSession, ch: OtpChallenge) -> int:
    return int(await db.scalar(select(func.count()).select_from(OtpDelivery).where(
        OtpDelivery.challenge_id == ch.id, OtpDelivery.cycle == (ch.resend_count or 0),
        OtpDelivery.channel.in_((WA, SMS)), OtpDelivery.status != "skipped")) or 0)


async def _any_delivered(db: AsyncSession, ch: OtpChallenge) -> bool:
    if ch.status in DELIVERED or ch.wa_status in DELIVERED or ch.sms_status == "delivered":
        return True
    return bool(await db.scalar(select(OtpDelivery.id).where(
        OtpDelivery.challenge_id == ch.id, OtpDelivery.cycle == (ch.resend_count or 0),
        OtpDelivery.result == "delivered").limit(1)))


async def can_request_sms(db: AsyncSession, ch: OtpChallenge, now: Optional[datetime] = None) -> bool:
    """An extra SMS the user may ask for: only once the automatic cycle has
    stopped without reaching them (while it runs, SMS comes by itself)."""
    now = now or utcnow()
    if ch.purpose not in REQUESTED_SMS_PURPOSES or ch.status in TERMINAL:
        return False
    if ch.status != "failed" or ch.status_reason not in CYCLE_STOP_REASONS:
        return False
    if ch.channel == "device" or _aw(ch.expires_at) <= now:
        return False
    if await _any_delivered(db, ch):
        return False
    if not _ready(SMS, decrypt(ch.target_enc)):
        return False
    if await _cycle_sends(db, ch) >= MAX_SENDS:
        return False
    if await limits.paid_room(db, _who(ch), now, sms_only=True) is not None:
        return False
    p = _concrete(SMS, decrypt(ch.target_enc))
    return await costs.allowed(db, "sms", ch.country, now, getattr(p, "name", None))


ADMIN_APPROVED = "admin_approved"


async def admin_approved(db: AsyncSession, ch: OtpChallenge) -> bool:
    """Support approved this live request from the customer's file (owner,
    02-12): the waiting app fills the code in by itself."""
    return bool(await db.scalar(select(OtpEvent.id).where(
        OtpEvent.challenge_id == ch.id, OtpEvent.kind == ADMIN_APPROVED).limit(1)))


async def status_view(db: AsyncSession, ch: OtpChallenge) -> dict:
    now = utcnow()
    if _expire_if_due(ch, now):
        await db.flush()
    extra = {}
    # Only the device that started the request knows its id, and verifying
    # still needs that device's signature: the code is handed back to it
    # only after support approved it.
    if (ch.status not in TERMINAL and ch.status_reason != "denied" and ch.code_enc
            and await admin_approved(db, ch)):
        code = decrypt(ch.code_enc)
        if code:
            extra = {"approved": True, "code": code}
    if ch.status == "failed" and ch.status_reason in CYCLE_STOP_REASONS:
        ar, en = MESSAGES["otp_delivery_failed"]
        extra.update({"delivery_error": "otp_delivery_failed",
                      "delivery_message_ar": ar, "delivery_message_en": en,
                      "can_resend": ch.resend_count < settings.AUTH_OTP_MAX_RESENDS})
    return {
        **extra,
        "challenge_id": str(ch.id),
        "status": ch.status,
        "channel": ch.channel,
        "can_request_sms": await can_request_sms(db, ch, now),
        "resend_after": resend_after(ch, now),
        "expires_in": max(int((_aw(ch.expires_at) - now).total_seconds()), 0)
        if ch.status not in TERMINAL else 0,
        "attempts_left": max(ch.max_attempts - ch.attempts, 0),
    }


async def _supersede_current(db: AsyncSession, ch: OtpChallenge, now: datetime) -> None:
    d = await _current_row(db, ch)
    if d is not None and d.result is None:
        _finish(d, "unknown", now, "superseded")


def _phone_cycle_reset(ch: OtpChallenge, now: datetime) -> None:
    ch.cycle_pos = 0
    ch.wa_skip = False
    ch.wa_message_id = None
    ch.wa_status = None
    ch.wa_error_code = None
    ch.wa_attempts = 0
    ch.sms_status = None
    ch.sms_message_id = None
    ch.delivery_deadline_at = None
    ch.status_reason = None
    ch.next_action_at = now


async def resend(db: AsyncSession, ch: OtpChallenge, channel: Optional[str] = None,
                 *, has_trusted_device: bool = False) -> OtpChallenge:
    now = utcnow()
    if _expire_if_due(ch, now):
        await db.commit()
        raise OtpError("otp_expired", 410)
    if ch.status in TERMINAL:
        raise OtpError("otp_already_used" if ch.status == "verified" else f"otp_{ch.status}", 409)
    if ch.status_reason == "denied":
        raise OtpError("otp_denied", 403)
    channel = channel or ("whatsapp" if ch.channel == "sms" else ch.channel)
    if channel not in CHANNELS:
        raise OtpError("channel_not_allowed")
    phone = decrypt(ch.target_enc)
    if channel == "sms":
        # One more SMS of the SAME code once the cycle stopped unreached.
        if not await can_request_sms(db, ch, now):
            raise OtpError("sms_not_allowed", 409)
        await _requests_ok(db, _who(ch), now)
        hit = await limits.paid_room(db, _who(ch), now, sms_only=True)
        if hit is not None:
            raise OtpError("otp_rate_limited", 429, retry_after=hit.retry_after)
        ch.status = "queued"
        ch.status_reason = "user_requested_sms"
        ch.next_action_at = now
        await _event(db, ch.id, "sms_requested", SMS)
        await db.flush()
        return ch
    if ch.purpose in DEVICE_ONLY_PURPOSES and channel != "device":
        raise OtpError("channel_not_allowed")
    if channel == "device" and (ch.purpose not in DEVICE_CHANNEL_PURPOSES
                                or not has_trusted_device):
        raise OtpError("channel_not_allowed")
    if channel == "whatsapp" and ch.channel == "device" and ch.purpose == "new_device":
        # "I don't have my phone" (owner 05-12): the phone cycle starts now
        # with the same code (no phone message was sent yet: no cool-down).
        # Not a new request (same code), but it starts paid messages.
        await _paid_ok(db, _who(ch), now)
        if not await _begin_phone_cycle(db, ch, now, reason="user_no_phone"):
            raise OtpError("otp_unavailable", 503)
        await db.flush()
        return ch
    wait = resend_after(ch, now)
    if wait > 0:
        raise OtpError("otp_cooldown", 429, retry_after=wait)
    if ch.resend_count >= settings.AUTH_OTP_MAX_RESENDS:
        raise OtpError("otp_resend_limit", 429)
    await _requests_ok(db, _who(ch), now)
    first = None
    wa_ok, wa_err = True, None
    if channel == "whatsapp":
        await _paid_ok(db, _who(ch), now)
        wa_ok, wa_err = await _wa_usable(db, phone, ch.country, now)
        first = _first_position(ch, phone, wa_ok=wa_ok,
                                sms_ok=await _sms_usable(db, _who(ch), phone, ch.country, now))
        if first is None:
            raise OtpError("otp_unavailable", 503)
    await _supersede_current(db, ch, now)
    # Fresh code: the previous one dies (single use) and the cycle restarts.
    code = new_code()
    ch.code_hmac = code_hmac(str(ch.id), code)
    ch.code_enc = encrypt(code)
    ch.resend_count += 1
    _phone_cycle_reset(ch, now)
    ch.wa_skip = not wa_ok
    ch.wa_error_code = wa_err[:40] if wa_err else None
    ch.last_sent_at = now
    # A fresh code gets a fresh TTL (bounded by the resend limit).
    ch.expires_at = now + timedelta(seconds=settings.AUTH_OTP_TTL_SECONDS)
    if channel == "device":
        d = _new_delivery(ch, "device", phone, now)
        db.add(d)
        ch.current_delivery_id = d.id
        ch.channel = "device"
        ch.status = "queued"
    else:
        claimed = await _claim_step_no(db, ch)
        if not claimed:
            raise OtpError("otp_cooldown", 429, retry_after=1)
        _add_step_row(db, ch, first[0], first[1], phone, now)
    await _event(db, ch.id, "resend", channel)
    if wa_err:
        await _event(db, ch.id, "wa_setup_error", WA, wa_err)
    await db.flush()
    return ch


async def _claim_step_no(db: AsyncSession, ch: OtpChallenge) -> bool:
    """Compare-and-set on step_no: one writer per step number (the unique
    index on otp_deliveries is the second guard)."""
    n = ch.step_no or 0
    res = await db.execute(
        update(OtpChallenge)
        .where(OtpChallenge.id == ch.id, OtpChallenge.step_no == n)
        .values(step_no=n + 1)
        .execution_options(synchronize_session=False))
    return (res.rowcount or 0) == 1


async def _begin_phone_cycle(db: AsyncSession, ch: OtpChallenge, now: datetime,
                             reason: str) -> bool:
    """new_device: from the trusted-device channel to the phone cycle (same
    code). False when neither WhatsApp nor the country's SMS can be used."""
    phone = decrypt(ch.target_enc)
    if not phone or ch.purpose != "new_device":
        return False
    wa_ok, wa_err = await _wa_usable(db, phone, ch.country, now)
    first = _first_position(ch, phone, wa_ok=wa_ok,
                            sms_ok=await _sms_usable(db, _who(ch), phone, ch.country, now))
    if first is None:
        return False
    d = await _current_row(db, ch)
    if not await _claim_step_no(db, ch):
        return False
    if d is not None and d.channel == "device" and d.result is None:
        _finish(d, "unknown", now, "device_timeout" if reason == "device_timeout" else None)
    _phone_cycle_reset(ch, now)
    ch.wa_skip = not wa_ok
    ch.wa_error_code = wa_err[:40] if wa_err else None
    ctx = dict(ch.context or {})
    ctx["device_first"] = True  # the trusted device may still approve
    ch.context = ctx
    _add_step_row(db, ch, first[0], first[1], phone, now)
    await _event(db, ch.id, reason, WA)
    if wa_err:
        await _event(db, ch.id, "wa_setup_error", WA, wa_err)
    return True


async def _provider_confirms(db: AsyncSession, ch: OtpChallenge, code: str):
    """Codes a provider made itself (SMS.to Verify WhatsApp, Tawked Verify
    SMS). Accepted ONLY on that provider's explicit success for a message of
    THIS challenge's current code cycle (bound to its number), never on
    format or on delivery. The caller holds the challenge row lock and
    counts the attempt, so a code is never accepted twice or guessed past
    max_attempts; each provider also enforces its own expiry and tries."""
    rows = (await db.execute(
        select(OtpDelivery.channel, OtpDelivery.provider_message_id).where(
            OtpDelivery.challenge_id == ch.id,
            OtpDelivery.cycle == (ch.resend_count or 0),
            OtpDelivery.provider_message_id.is_not(None),
            OtpDelivery.channel.in_((WA, SMS)),
            OtpDelivery.status.not_in(("failed", "skipped")))
        .order_by(OtpDelivery.step.desc()).limit(6))).all()
    seen: set = set()
    expired = False
    for kind, message_id in rows:
        if (kind, message_id) in seen:
            continue
        seen.add((kind, message_id))
        check = getattr(providers.get(kind), "check_external", None)
        if check is None:
            continue
        try:
            verdict = await check(message_id, code)
            if verdict is True:
                await _event(db, ch.id, "provider_confirmed", kind)
                return True
            if verdict == "expired":
                expired = True
        except Exception as exc:  # noqa: BLE001 - a provider error is "not confirmed"
            logger.warning("otp_external_check_failed", channel=kind,
                           error=type(exc).__name__)
    # Only the provider's code was sent and the provider's time for it is
    # over: say so (ask for a new code), not «wrong code» (owner 06-12).
    return "expired" if expired else False


async def verify(db: AsyncSession, challenge_id, code: str, *,
                 purposes: Iterable[str]) -> tuple[OtpChallenge, Optional[dict], Optional[str]]:
    """Check a code. Wrong codes are COMMITTED (attempts survive the error).

    Returns (challenge, payload, phone_e164) — the challenge is marked
    verified in the caller's transaction (consumed together with the
    account change it authorizes).
    """
    ch = await get(db, challenge_id, lock=True)
    if ch is None or ch.purpose not in set(purposes):
        raise OtpError("otp_not_found", 404)
    now = utcnow()
    if _expire_if_due(ch, now):
        await db.commit()
        raise OtpError("otp_expired", 410)
    if ch.status == "verified":
        raise OtpError("otp_already_used", 409)
    if ch.status == "locked":
        raise OtpError("otp_locked", 423)
    if ch.status == "expired":
        raise OtpError("otp_expired", 410)
    if ch.status_reason == "denied":
        raise OtpError("otp_denied", 403)
    clean = "".join(c for c in (code or "") if c.isdigit())
    matched = len(clean) == 6 and code_matches(str(ch.id), clean, ch.code_hmac)
    if not matched and 4 <= len(clean) <= 8:
        verdict = await _provider_confirms(db, ch, clean)
        if verdict == "expired":
            await _event(db, ch.id, "provider_expired")
            await db.commit()
            raise OtpError("otp_provider_expired", 410)
        matched = verdict is True
    if not matched:
        ch.attempts += 1
        left = max(ch.max_attempts - ch.attempts, 0)
        if left == 0:
            ch.status = "locked"
            _wipe(ch)
            ch.payload_enc = None
            await _event(db, ch.id, "locked")
            await db.commit()
            raise OtpError("otp_locked", 423)
        await _event(db, ch.id, "wrong_code")
        await db.commit()
        raise OtpError("otp_invalid_code", 400, extra={"attempts_left": left})
    payload = decrypt_json(ch.payload_enc)
    phone = decrypt(ch.target_enc)
    ch.status = "verified"
    ch.verified_at = now
    ch.consumed_at = now
    _wipe(ch)
    ch.payload_enc = None
    await _event(db, ch.id, "verified", ch.channel)
    await db.flush()
    return ch, payload, phone


async def deny(db: AsyncSession, ch: OtpChallenge) -> None:
    if ch.status in TERMINAL:
        return
    ch.status = "failed"
    ch.status_reason = "denied"
    _wipe(ch)
    ch.payload_enc = None
    await _event(db, ch.id, "denied", ch.channel)
    await db.flush()


def reveal_code(ch: OtpChallenge) -> Optional[str]:
    """Plain code for the authenticated device channel (approvals only). The
    trusted device may still approve after the phone cycle took over."""
    if ch.purpose not in DEVICE_CHANNEL_PURPOSES or ch.status in TERMINAL or ch.status_reason == "denied":
        return None
    device_first = isinstance(ch.context, dict) and bool(ch.context.get("device_first"))
    if ch.channel != "device" and not device_first:
        return None
    return decrypt(ch.code_enc)


# ── Background processing ──
def kick(challenge_id) -> None:
    """Process now (after the caller committed). Restart-safe: if this task
    dies, the worker picks the due action up from ``next_action_at``."""
    if not kick_enabled:
        return
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return
    task = loop.create_task(process(challenge_id))
    _tasks.add(task)
    task.add_done_callback(_tasks.discard)


async def process(challenge_id) -> None:
    try:
        async with _factory() as db:
            await _process(db, challenge_id)
    except Exception as exc:  # noqa: BLE001 - never crash the worker
        logger.warning("otp_process_failed", error=type(exc).__name__)


async def _lock_for_processing(db: AsyncSession, challenge_id, *,
                               wait: bool = False) -> Optional[OtpChallenge]:
    q = (select(OtpChallenge).where(OtpChallenge.id == UUID(str(challenge_id)))
         .execution_options(populate_existing=True))
    if db.get_bind().dialect.name == "postgresql":
        q = q.with_for_update() if wait else q.with_for_update(skip_locked=True)
    return (await db.execute(q)).scalar_one_or_none()


async def _current_row(db: AsyncSession, ch: OtpChallenge) -> Optional[OtpDelivery]:
    if not ch.current_delivery_id:
        return None
    return (await db.execute(
        select(OtpDelivery).where(OtpDelivery.id == ch.current_delivery_id)
        .execution_options(populate_existing=True))).scalar_one_or_none()


def _ms(d: OtpDelivery, now: datetime) -> int:
    start = _aw(d.created_at) or now
    return max(int((now - start).total_seconds() * 1000), 0)


def _finish(d: OtpDelivery, result: str, now: datetime,
            error_code: Optional[str] = None) -> None:
    """Record a step's outcome. A provider's definite answer (delivered /
    failed) may replace an inferred one (sent_no_receipt / unknown); a
    delivery always wins."""
    old = d.result
    if old is None or result == "delivered" or (
            result == "failed" and old in ("sent_no_receipt", "unknown")):
        if old != result:
            d.result = result
            d.latency_ms = _ms(d, now)
    if error_code and not d.error_code:
        d.error_code = str(error_code)[:40]


def _stop(ch: OtpChallenge, reason: str) -> None:
    ch.status = "failed"
    ch.status_reason = reason
    ch.next_action_at = None
    ch.delivery_deadline_at = None


async def _process(db: AsyncSession, challenge_id) -> None:
    # Each pass holds the challenge row lock (SKIP LOCKED: one processor per
    # challenge) and does one thing; a finished step continues at once.
    for _ in range(16):
        ch = await _lock_for_processing(db, challenge_id)
        if ch is None:
            await db.rollback()
            return
        again = await _step_once(db, ch)
        if not again:
            return


async def _step_once(db: AsyncSession, ch: OtpChallenge) -> bool:
    now = utcnow()
    if _expire_if_due(ch, now):
        await _event(db, ch.id, "expired")
        await db.commit()
        return False
    if ch.status in TERMINAL or ch.status_reason == "denied":
        ch.next_action_at = None
        await db.commit()
        return False
    due = _aw(ch.next_action_at)
    if due is None or due > now:
        await db.commit()
        return False
    if ch.status in DELIVERED:
        ch.next_action_at = None
        await db.commit()
        return False
    if ch.channel == "device":
        if ch.status == "queued":
            await _dispatch_device(db, ch, now)
            await db.commit()
            return False
        # Not approved on a trusted device in time: the phone cycle starts
        # (never for a device-only code: it simply expires).
        if ch.purpose != "new_device" or not await _begin_phone_cycle(
                db, ch, now, reason="device_timeout"):
            ch.next_action_at = None
        await db.commit()
        return ch.channel != "device"
    d = await _current_row(db, ch)
    if d is not None and d.result is None and d.channel in (WA, SMS):
        if d.status == "queued":
            await _send_step(db, ch, d)
            return True
        if d.status == "sending":
            # A send whose outcome was never recorded (process died): its
            # deadline makes it «unknown»; the next step follows.
            deadline = _aw(ch.delivery_deadline_at) or _step_deadline(d, now)
            if now < deadline:
                ch.next_action_at = deadline
                await db.commit()
                return False
            _finish(d, "unknown", now, "send_unconfirmed")
            await _event(db, ch.id, "step_unknown", d.channel)
            ch.next_action_at = now
            await db.commit()
            return True
        finished = await _follow_up(db, ch, d, now)
        await db.commit()
        return finished and ch.status not in DELIVERED
    if await _any_delivered(db, ch):
        ch.next_action_at = None
        await db.commit()
        return False
    return await _advance(db, ch, now)


async def _advance(db: AsyncSession, ch: OtpChallenge, now: datetime) -> bool:
    """Previous step finished unreached: claim the next one (or stop)."""
    phone = decrypt(ch.target_enc)
    forced_sms = ch.status_reason == "user_requested_sms"
    sends = await _cycle_sends(db, ch)
    pos = ch.cycle_pos or 0
    skipped_run = 0
    chan: Optional[str] = None
    while True:
        pos += 1
        chan = SMS if forced_sms else plan_channel(ch.purpose, pos)
        if chan is None:
            _stop(ch, "all_steps_failed")
            break
        if sends >= MAX_SENDS:
            _stop(ch, "max_sends")
            chan = None
            break
        if chan == WA and ch.wa_skip:
            skip = True
        elif chan == SMS and not _ready(SMS, phone):
            _note_sms_not_configured(phone)
            await _event(db, ch.id, "sms_provider_not_configured", SMS, _sms_route(phone))
            skip = True
        elif chan == SMS and await limits.paid_room(db, _who(ch), now,
                                                    sms_only=True) is not None:
            # This number / account / device / IP had its SMS share: the
            # cycle goes on with WhatsApp (cheaper) instead.
            await _event(db, ch.id, "sms_limit_reached", SMS)
            logger.warning("otp_sms_limit_reached", route=_sms_route(phone))
            skip = True
        elif chan == SMS and not await _budget_ok(
                db, SMS, ch.country, getattr(_concrete(SMS, phone), "name", None), now):
            await _event(db, ch.id, "sms_budget_exceeded", SMS)
            logger.warning("otp_sms_budget_exceeded", route=_sms_route(phone))
            skip = True
        else:
            skip = False
        if not skip:
            break
        if forced_sms:
            _stop(ch, "no_channel")
            chan = None
            break
        skipped_run += 1
        if skipped_run >= len(PLAN_CYCLE):
            _stop(ch, "no_channel")
            chan = None
            break
    if chan is None:
        await _event(db, ch.id, "cycle_failed", ch.channel, ch.status_reason)
        logger.info("otp_cycle_failed", reason=ch.status_reason, purpose=ch.purpose)
        await db.commit()
        return False
    # Automatic steps are not requests: only the paid-message limits apply.
    try:
        await _paid_ok(db, _who(ch), now)
    except OtpError:
        _stop(ch, "rate_limited")
        await _event(db, ch.id, "cycle_failed", ch.channel, "rate_limited")
        await db.commit()
        return False
    if not await _claim_step_no(db, ch):
        await db.rollback()
        return False
    _add_step_row(db, ch, pos, chan, phone, now)
    if forced_sms:
        ch.status_reason = None
    try:
        await db.commit()
    except IntegrityError:
        await db.rollback()
        logger.warning("otp_step_duplicate_blocked")
        return False
    return True


def sms_callback_url(delivery_id) -> Optional[str]:
    base = (settings.API_BASE_URL or "").rstrip("/")
    if not base.startswith("https://"):
        return None
    token = f"{delivery_id}.{sign_token('smsto', str(delivery_id))}"
    return f"{base}{settings.API_PREFIX}/webhooks/smsto/{token}"


async def _send_step(db: AsyncSession, ch: OtpChallenge, d: OtpDelivery) -> None:
    """Send ONE step: claim the row (queued → sending, durable BEFORE the
    provider call), call the provider, record what it said."""
    now = utcnow()
    channel = d.channel
    deadline_s = (settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS if channel == WA
                  else SMS_DEADLINE_SECONDS)
    claimed = await db.execute(
        update(OtpDelivery).where(OtpDelivery.id == d.id, OtpDelivery.status == "queued")
        .values(status="sending", updated_at=now)
        .execution_options(synchronize_session=False))
    if (claimed.rowcount or 0) != 1:
        await db.rollback()
        return
    d.status = "sending"
    ch.status = "sent" if channel == WA else "fallback_sms"
    ch.delivery_deadline_at = now + timedelta(seconds=deadline_s)
    ch.next_action_at = ch.delivery_deadline_at  # resume point if we die mid-send
    if channel == WA:
        ch.wa_attempts = (ch.wa_attempts or 0) + 1
    else:
        ch.sms_sent = True  # an SMS step was claimed (admin / legacy field)
    await db.commit()

    phone = decrypt(ch.target_enc)
    code = decrypt(ch.code_enc)
    provider = providers.get(channel)
    concrete = providers.resolve(provider, phone)
    skipped = True
    if provider is None or concrete is None or not phone or not code:
        result = providers.SendResult(ok=False, error_code="not_configured", permanent=True)
    elif not concrete.configured():
        result = providers.SendResult(
            ok=False, permanent=True,
            error_code=getattr(concrete, "unconfigured_code", None)
            or (f"{_sms_route(phone)}_sms_not_configured" if channel == SMS else "not_configured"))
    elif not await _budget_ok(db, channel, ch.country, getattr(concrete, "name", None), now):
        result = providers.SendResult(ok=False, error_code="budget_exceeded", permanent=True)
    elif channel == WA and await providers.whatsapp_blocked(concrete):
        # Meta takes the message and drops it when the account may not send.
        result = providers.SendResult(ok=False, error_code=providers.WA_BLOCKED, permanent=True)
    else:
        skipped = False
        try:
            if channel == WA:
                result = await provider.send_code(to_e164=phone, code=code, locale=ch.locale)
            else:
                extra = {}
                app_hash = ((ch.context or {}).get("sms_hash")
                            if isinstance(ch.context, dict) else None)
                if app_hash:
                    extra["app_hash"] = app_hash
                result = await provider.send_code(to_e164=phone, code=code, locale=ch.locale,
                                                  callback_url=sms_callback_url(d.id), **extra)
        except Exception as exc:  # noqa: BLE001 - a provider bug is a failed step
            logger.warning("otp_send_crashed", channel=channel, error=type(exc).__name__)
            result = providers.SendResult(ok=False, error_code="send_exception", permanent=True)

    # Record under the lock again (another processor may have run meanwhile).
    ch = await _lock_for_processing(db, ch.id, wait=True)
    d = await _current_row(db, ch) if ch is not None else None
    if ch is None or d is None or d.status != "sending":
        await db.commit()
        return
    now = utcnow()
    if result.ok:
        d.status = "accepted"
        d.provider_message_id = result.message_id
        d.cost_usd = result.cost_usd if result.cost_usd is not None else costs.estimate(
            channel, ch.country)
        ch.last_sent_at = now
        if channel == WA:
            ch.wa_message_id = result.message_id
            ch.wa_status = "accepted"
            ch.wa_error_code = None
        else:
            ch.sms_sent = True
            ch.sms_message_id = result.message_id
            ch.sms_status = "accepted"
        await _event(db, ch.id, "wa_accepted" if channel == WA else "sms_accepted", channel,
                     f"step {d.step}")
        await db.flush()
        await _budget_warnings(db, channel, d.provider, now)
        if ch.status in TERMINAL or ch.status_reason == "denied":
            ch.next_action_at = None
        else:
            ch.status = "sent" if channel == WA else "fallback_sms"
            ch.delivery_deadline_at = now + timedelta(seconds=deadline_s)
            ch.next_action_at = _next_check(ch, d, now)
        await db.commit()
        return
    d.status = "skipped" if skipped else "failed"
    d.error_title = result.error_title
    _finish(d, "failed", now, result.error_code)
    if channel == WA:
        ch.wa_status = "failed"
        ch.wa_error_code = (result.error_code or "")[:40] or None
        if providers.whatsapp_setup_error(result.error_code):
            ch.wa_skip = True
            logger.warning("otp_whatsapp_setup_error", code=result.error_code)
            await _event(db, ch.id, "wa_setup_error", WA, result.error_code)
        else:
            await _event(db, ch.id, "wa_failed", WA, result.error_code)
    else:
        ch.sms_status = "failed"
        if skipped and (result.error_code or "").endswith("not_configured"):
            _note_sms_not_configured(phone)
        await _event(db, ch.id, "sms_failed", SMS, result.error_code)
    if ch.status not in TERMINAL:
        ch.status = "queued"
        ch.delivery_deadline_at = None
        ch.next_action_at = now
    await db.commit()


# WhatsApp status reads before the deadline (s after the send): SMS.to
# marks a failed WhatsApp within ~20 s but does not call back; the deadline
# read is the last one.
WA_EARLY_AT = (15, 25)
# SMS status reads (s after the send) before the SMS deadline read.
SMS_POLL_AT = (10, 30)
SMS_POLL_SECONDS = SMS_POLL_AT[0]  # kept for callers / tests
_POLLED = frozenset({"sent", "delivered", "read", "failed"})


def _wa_polls(provider) -> bool:
    return getattr(provider, "fetch_status", None) is not None


def _sms_polls(provider, message_id: Optional[str]) -> bool:
    polls = getattr(provider, "polls", None)
    if polls is not None:
        return bool(polls(message_id))
    return getattr(provider, "fetch_status", None) is not None


def _next_check(ch: OtpChallenge, d: OtpDelivery, now: datetime) -> Optional[datetime]:
    sent = _aw(ch.last_sent_at) or now
    deadline = _aw(ch.delivery_deadline_at)
    if d.channel == WA:
        polls = _wa_polls(_concrete(WA, decrypt(ch.target_enc)))
        schedule = WA_EARLY_AT
    else:
        polls = _sms_polls(providers.get(SMS), d.provider_message_id)
        schedule = SMS_POLL_AT
    if polls and d.provider_message_id:
        for t in schedule:
            at = sent + timedelta(seconds=t)
            if at > now and (deadline is None or at < deadline):
                return at
    return deadline


async def _read_status(ch: OtpChallenge, d: OtpDelivery) -> Optional[tuple]:
    if not d.provider_message_id:
        return None
    if d.channel == WA:
        fetch = getattr(_concrete(WA, decrypt(ch.target_enc)), "fetch_status", None)
    else:
        provider = providers.get(SMS)
        fetch = (getattr(provider, "fetch_status", None)
                 if _sms_polls(provider, d.provider_message_id) else None)
    if fetch is None:
        return None
    try:
        return await fetch(d.provider_message_id)
    except Exception as exc:  # noqa: BLE001 - a status read never breaks the flow
        logger.warning("otp_status_read_failed", channel=d.channel, error=type(exc).__name__)
        return None


def _step_deadline(d: OtpDelivery, now: datetime) -> datetime:
    """A step's own deadline from its row (never "already over" by default)."""
    seconds = (settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS if d.channel == WA
               else SMS_DEADLINE_SECONDS)
    return (_aw(d.created_at) or now) + timedelta(seconds=seconds)


async def _follow_up(db: AsyncSession, ch: OtpChallenge, d: OtpDelivery,
                     now: datetime) -> bool:
    """A step in flight is due: read the provider's own status (early reads
    and the deadline read). True when the step is finished."""
    answer = await _read_status(ch, d)
    status = (answer[0] if answer else None) or None
    error = answer[1] if answer and len(answer) > 1 else None
    if status in DELIVERED or (d.channel == SMS and status == "delivered"):
        await _mark_delivered(db, ch, d, "read" if status == "read" else "delivered", now)
        return True
    if status == "failed":
        await _step_failed(db, ch, d, error, now)
        return True
    if status == "sent":
        if d.channel == WA:
            if _WA_RANK.get("sent", 0) > _WA_RANK.get(d.status, 0):
                d.status = "sent"
            ch.wa_status = "sent" if ch.wa_status in (None, "accepted") else ch.wa_status
        else:
            if d.status in ("queued", "sending", "accepted"):
                d.status = "sent"
            if ch.sms_status != "sent":
                ch.sms_status = "sent"
                await _event(db, ch.id, "sms_provider_success", SMS)
    deadline = _aw(ch.delivery_deadline_at) or _step_deadline(d, now)
    if now < deadline:
        ch.next_action_at = _next_check(ch, d, now)
        return False
    # Deadline: no delivered/read → the step is over (accepted by the
    # provider, never confirmed on the handset).
    _finish(d, "sent_no_receipt", now)
    await _event(db, ch.id, "wa_timeout" if d.channel == WA else "sms_timeout", d.channel,
                 status or "no_answer")
    ch.status = "queued"
    ch.delivery_deadline_at = None
    ch.next_action_at = now
    return True


async def _mark_delivered(db: AsyncSession, ch: OtpChallenge, d: OtpDelivery, status: str,
                          now: datetime) -> None:
    if d.channel == WA:
        if _WA_RANK.get(status, 0) > _WA_RANK.get(d.status, 0):
            d.status = status
    else:
        d.status = "delivered"
    _finish(d, "delivered", now)
    current_cycle = d.cycle is None or d.cycle == (ch.resend_count or 0)
    if not current_cycle or ch.status in TERMINAL or ch.status_reason == "denied":
        return
    if d.channel == WA:
        ch.wa_status = status if _WA_RANK.get(status, 0) > _WA_RANK.get(
            ch.wa_status or "", 0) else ch.wa_status
    else:
        ch.sms_status = "delivered"
    if ch.status != "read":
        ch.status = status if d.channel == WA else "delivered"
    if ch.status_reason in CYCLE_STOP_REASONS:
        ch.status_reason = None
    ch.next_action_at = None
    ch.delivery_deadline_at = None
    await _event(db, ch.id, f"{d.channel}_delivered", d.channel, f"step {d.step}")


async def _step_failed(db: AsyncSession, ch: OtpChallenge, d: OtpDelivery,
                       error_code: Optional[str], now: datetime) -> None:
    if d.status not in DELIVERED:
        d.status = "failed"
    _finish(d, "failed", now, error_code)
    in_flight = (d.id == ch.current_delivery_id and ch.status not in TERMINAL
                 and ch.status_reason != "denied" and ch.status not in DELIVERED)
    if d.channel == WA:
        if d.id == ch.current_delivery_id:
            ch.wa_status = "failed"
            ch.wa_error_code = (error_code or "")[:40] or None
        if providers.whatsapp_setup_error(error_code) and in_flight:
            ch.wa_skip = True
            await _event(db, ch.id, "wa_setup_error", WA, error_code)
        else:
            await _event(db, ch.id, "wa_failed", WA, error_code)
    else:
        if d.id == ch.current_delivery_id:
            ch.sms_status = "failed"
        await _event(db, ch.id, "sms_failed", SMS, error_code)
    if in_flight:
        ch.status = "queued"
        ch.delivery_deadline_at = None
        ch.next_action_at = now


async def _dispatch_device(db: AsyncSession, ch: OtpChallenge, now: datetime) -> None:
    d = await _current_row(db, ch)
    if d is None or d.channel != "device":
        d = _new_delivery(ch, "device", None, now)
        db.add(d)
        ch.current_delivery_id = d.id
    try:
        from .device_channel import notify_approval

        await notify_approval(db, ch)
    except Exception as exc:  # noqa: BLE001 - the in-app row is best-effort too
        logger.warning("otp_device_push_failed", error=type(exc).__name__)
    d.status = "sent"
    ch.status = "sent"
    ch.last_sent_at = now
    # Not approved within the wait → the phone cycle (when the account has
    # a number to send to).
    ch.next_action_at = (now + timedelta(seconds=DEVICE_WAIT_SECONDS)
                         if ch.target_enc else None)
    await _event(db, ch.id, "device_notified", "device")


# ── Delivery receipts ──
async def _first_receipt(db: AsyncSession, key: str, kind: str, channel: str,
                         detail: Optional[str]) -> bool:
    """Record a webhook receipt once (unique dedupe_key). False = duplicate."""
    key = key[:200]
    row = OtpEvent(kind=kind, channel=channel, dedupe_key=key,
                   detail=(detail or None) and str(detail)[:200])
    if db.get_bind().dialect.name == "postgresql":
        try:
            async with db.begin_nested():
                db.add(row)
                await db.flush()
            return True
        except IntegrityError:
            return False
    exists = (await db.execute(select(OtpEvent.id).where(OtpEvent.dedupe_key == key))).first()
    if exists:
        return False
    db.add(row)
    await db.flush()
    return True


async def apply_whatsapp_status(db: AsyncSession, *, message_id: str, status: str,
                                error_code: Optional[str] = None,
                                event_key: Optional[str] = None) -> Optional[UUID]:
    """Idempotent. Returns the challenge id when it needs processing."""
    status = (status or "").lower()
    if status not in ("sent", "delivered", "read", "failed"):
        return None
    key = event_key or f"wa:{message_id}:{status}"
    if not await _first_receipt(db, key, f"wa_webhook_{status}", "whatsapp", error_code):
        return None  # duplicate receipt
    d = (await db.execute(select(OtpDelivery).where(
        OtpDelivery.provider_message_id == message_id, OtpDelivery.channel == WA)
        .order_by(OtpDelivery.created_at.desc()).limit(1))).scalar_one_or_none()
    if d is None:
        return None
    ch = await get(db, d.challenge_id, lock=True)
    if ch is None:
        return None
    now = utcnow()
    if status == "failed":
        if d.status in DELIVERED:
            return None
        if _expire_if_due(ch, now) or ch.status in TERMINAL:
            d.status = "failed"
            _finish(d, "failed", now, error_code)
            return None
        await _step_failed(db, ch, d, error_code, now)
        return ch.id if ch.status == "queued" and ch.next_action_at is not None else None
    if status in DELIVERED:
        await _mark_delivered(db, ch, d, status, now)
        return None
    if _WA_RANK.get(status, 0) > _WA_RANK.get(d.status, 0):
        d.status = status
    if ch.current_delivery_id == d.id and _WA_RANK.get(status, 0) > _WA_RANK.get(
            ch.wa_status or "", 0):
        ch.wa_status = status
    return None


SMS_DELIVERED = frozenset({"delivered", "delivrd", "success", "succeeded", "completed"})
SMS_FAILED = frozenset({"failed", "undelivered", "undeliv", "rejected", "expired", "error",
                        "unknown_error", "invalid", "blocked"})


async def apply_sms_status(db: AsyncSession, *, delivery_id, status: str,
                           error_code: Optional[str] = None) -> None:
    norm = (status or "").strip().lower().replace(" ", "_")
    key = f"sms:{delivery_id}:{norm}"
    if not await _first_receipt(db, key, f"sms_webhook_{norm[:20]}", "sms", error_code):
        return
    d = await db.get(OtpDelivery, UUID(str(delivery_id)))
    if d is None or d.channel != SMS:
        return
    ch = await get(db, d.challenge_id, lock=True)
    now = utcnow()
    if norm in SMS_DELIVERED:
        if ch is None:
            d.status = "delivered"
            _finish(d, "delivered", now)
            return
        await _mark_delivered(db, ch, d, "delivered", now)
    elif norm in SMS_FAILED:
        if d.status == "delivered":
            return
        if ch is None or ch.status in TERMINAL:
            d.status = "failed"
            _finish(d, "failed", now, error_code or norm)
            return
        await _step_failed(db, ch, d, error_code or norm, now)
    elif norm in ("sent", "queued", "accepted", "enroute", "scheduled", "pending"):
        if d.status in ("queued", "sending", "accepted"):
            d.status = "sent"


# ── Worker tick ──
async def run_due(limit: int = 25) -> int:
    """Process due actions + expire stale live challenges. Returns count."""
    now = utcnow()
    async with _factory() as db:
        ids = (await db.execute(
            select(OtpChallenge.id).where(
                OtpChallenge.next_action_at.is_not(None),
                OtpChallenge.next_action_at <= now,
                OtpChallenge.status.not_in(tuple(TERMINAL)),
            ).order_by(OtpChallenge.next_action_at).limit(limit)
        )).scalars().all()
        stale = (await db.execute(
            select(OtpChallenge).where(
                OtpChallenge.status.not_in(tuple(TERMINAL)),
                OtpChallenge.expires_at < now,
            ).limit(200)
        )).scalars().all()
        for ch in stale:
            _expire_if_due(ch, now)
        await db.commit()
    for cid in ids:
        await process(cid)
    return len(ids)
