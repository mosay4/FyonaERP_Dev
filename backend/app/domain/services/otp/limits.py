"""OTP abuse limits (owner 05-12 c).

Two separate kinds of limit, so one delivery cycle never uses up a user's
attempts:

* **Requests**: what the user asks for (a new code, a resend, "send me an
  SMS"). Counted per number, account, device and IP from ``otp_events``
  (``created`` / ``resend`` / ``sms_requested``). The automatic steps of a
  cycle (WhatsApp → WhatsApp → SMS → WhatsApp) are NOT requests.
* **Paid messages**: every real provider send (WhatsApp or SMS; skipped
  steps and the free device channel are not counted). Counted from
  ``otp_deliveries``. SMS has its own, lower limits: when only SMS is over,
  the cycle skips its SMS step and carries on with WhatsApp.

IP limits are wider (people behind one carrier / office network share an
IP), plus a limit on how many DIFFERENT numbers one IP may ask codes for:
that is what stops SMS pumping without blocking a shared network.

Every value is an env setting "hourly,daily" (see ``app.core.config``).
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Optional
from uuid import UUID

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.domain.entities.auth2_entities import OtpChallenge, OtpDelivery, OtpEvent

REQUEST_KINDS = ("created", "resend", "sms_requested")
PAID_CHANNELS = ("whatsapp", "sms")
WINDOWS = (timedelta(hours=1), timedelta(days=1))


class LimitHit(Exception):
    def __init__(self, scope: str, retry_after: int):
        super().__init__(scope)
        self.scope = scope
        self.retry_after = retry_after


def pair(raw: str, default: tuple[int, int]) -> tuple[int, int]:
    try:
        a, b = (int(x) for x in str(raw).split(","))
        return a, b
    except (ValueError, TypeError):
        return default


def _aw(value: Optional[datetime]) -> Optional[datetime]:
    if value is None:
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _retry(oldest: Optional[datetime], window: timedelta, now: datetime) -> int:
    if oldest is None:
        return 60
    return max(int((_aw(oldest) + window - now).total_seconds()), 1)


@dataclass(frozen=True)
class Who:
    phone_h: Optional[str]
    ip: Optional[str]
    device_id: Optional[str]
    user_id: Optional[UUID]


def request_limits() -> tuple:
    return (
        ("phone", OtpChallenge.phone_hash, pair(settings.AUTH_OTP_REQ_CAP_PHONE, (12, 30))),
        ("account", OtpChallenge.user_id, pair(settings.AUTH_OTP_REQ_CAP_ACCOUNT, (12, 30))),
        ("device", OtpChallenge.device_id, pair(settings.AUTH_OTP_REQ_CAP_DEVICE, (12, 30))),
        ("ip", OtpChallenge.ip, pair(settings.AUTH_OTP_REQ_CAP_IP, (40, 150))),
    )


def paid_limits(sms_only: bool) -> tuple:
    if sms_only:
        return (
            ("phone", OtpDelivery.phone_hash, pair(settings.AUTH_OTP_SMS_CAP_PHONE, (3, 6))),
            ("account", OtpDelivery.user_id, pair(settings.AUTH_OTP_SMS_CAP_ACCOUNT, (3, 6))),
            ("device", OtpDelivery.device_id, pair(settings.AUTH_OTP_SMS_CAP_DEVICE, (3, 6))),
            ("ip", OtpDelivery.ip, pair(settings.AUTH_OTP_SMS_CAP_IP, (10, 40))),
        )
    return (
        ("phone", OtpDelivery.phone_hash, pair(settings.AUTH_OTP_CAP_PHONE, (12, 24))),
        ("account", OtpDelivery.user_id, pair(settings.AUTH_OTP_CAP_ACCOUNT, (12, 24))),
        ("device", OtpDelivery.device_id, pair(settings.AUTH_OTP_CAP_DEVICE, (12, 24))),
        ("ip", OtpDelivery.ip, pair(settings.AUTH_OTP_CAP_IP, (40, 150))),
    )


def _value(who: Who, scope: str):
    return {"phone": who.phone_h, "account": who.user_id, "device": who.device_id,
            "ip": who.ip}[scope]


async def check_request(db: AsyncSession, who: Who, now: datetime) -> None:
    """Raises LimitHit when the user asked for too many codes."""
    for scope, column, caps in request_limits():
        value = _value(who, scope)
        if value is None:
            continue
        for window, cap in zip(WINDOWS, caps):
            count, oldest = (await db.execute(
                select(func.count(), func.min(OtpEvent.created_at))
                .select_from(OtpEvent)
                .join(OtpChallenge, OtpChallenge.id == OtpEvent.challenge_id)
                .where(column == value, OtpEvent.kind.in_(REQUEST_KINDS),
                       OtpEvent.created_at >= now - window))).one()
            if (count or 0) >= cap:
                raise LimitHit(f"request_{scope}", _retry(oldest, window, now))
    # Shared networks: many requests per IP are fine, many NUMBERS are not.
    if who.ip and who.phone_h:
        caps = pair(settings.AUTH_OTP_IP_DISTINCT_NUMBERS, (10, 30))
        for window, cap in zip(WINDOWS, caps):
            since = now - window
            numbers = set((await db.execute(
                select(OtpChallenge.phone_hash).where(
                    OtpChallenge.ip == who.ip, OtpChallenge.created_at >= since,
                    OtpChallenge.phone_hash.is_not(None)).distinct())).scalars().all())
            if who.phone_h not in numbers and len(numbers) >= cap:
                oldest = await db.scalar(select(func.min(OtpChallenge.created_at)).where(
                    OtpChallenge.ip == who.ip, OtpChallenge.created_at >= since))
                raise LimitHit("ip_numbers", _retry(oldest, window, now))


async def paid_room(db: AsyncSession, who: Who, now: datetime, *,
                    sms_only: bool = False) -> Optional[LimitHit]:
    """None when one more paid message (any / SMS) is allowed."""
    for scope, column, caps in paid_limits(sms_only):
        value = _value(who, scope)
        if value is None:
            continue
        channels = ("sms",) if sms_only else PAID_CHANNELS
        for window, cap in zip(WINDOWS, caps):
            count, oldest = (await db.execute(
                select(func.count(), func.min(OtpDelivery.created_at)).where(
                    column == value, OtpDelivery.channel.in_(channels),
                    OtpDelivery.status != "skipped",
                    OtpDelivery.created_at >= now - window))).one()
            if (count or 0) >= cap:
                return LimitHit(("sms_" if sms_only else "paid_") + scope,
                                _retry(oldest, window, now))
    return None


def summary() -> dict:
    """The configured limits (admin report)."""
    def table(rows):
        return {scope: {"hourly": h, "daily": d} for scope, _c, (h, d) in rows}
    h, d = pair(settings.AUTH_OTP_IP_DISTINCT_NUMBERS, (10, 30))
    return {
        "requests": table(request_limits()),
        "paid_messages": table(paid_limits(False)),
        "sms_messages": table(paid_limits(True)),
        "ip_distinct_numbers": {"hourly": h, "daily": d},
    }
