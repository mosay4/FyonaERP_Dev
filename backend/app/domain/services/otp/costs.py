"""Cost guard: per-message estimates + daily/monthly budgets (USD).

Spend is the sum of ``otp_deliveries.cost_usd`` (set when a provider
ACCEPTED a message) in the UTC day / month. A send is allowed only if the
estimate fits the channel budget, the global budget AND the daily cap of the
provider that would send it (owner 05-12 c). Admin overrides in
``otp_budgets`` win over the env defaults (provider rows: "p:<name>").

A provider over its cap only closes THAT provider: the engine skips its step
and the cycle carries on with the other channel.
"""

from __future__ import annotations

import json
from datetime import datetime, timezone
from decimal import Decimal
from functools import lru_cache
from typing import Optional

from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.domain.entities.auth2_entities import OtpBudget, OtpDelivery, OtpEvent

CHANNELS = ("sms", "whatsapp", "global")
PROVIDER_PREFIX = "p:"
# Providers that send WhatsApp (their default daily cap is the WhatsApp one).
WA_PROVIDERS = frozenset({"smsto_verify_whatsapp", "whatsapp_cloud", "tawked_whatsapp",
                          "whatsapp_router"})


@lru_cache(maxsize=8)
def _table(raw: str) -> dict:
    try:
        data = json.loads(raw) if raw else {}
        return {str(k).upper(): float(v) for k, v in data.items()}
    except (ValueError, TypeError, AttributeError):
        return {}


def estimate(channel: str, country: Optional[str]) -> float:
    c = (country or "").upper()
    if channel == "whatsapp":
        return _table(settings.AUTH_OTP_COST_WHATSAPP_BY_COUNTRY).get(
            c, settings.AUTH_OTP_COST_WHATSAPP_DEFAULT_USD)
    if channel == "sms":
        return _table(settings.AUTH_OTP_COST_SMS_BY_COUNTRY).get(
            c, settings.AUTH_OTP_COST_SMS_DEFAULT_USD)
    return 0.0


def _defaults() -> dict:
    return {
        "sms": (settings.AUTH_OTP_BUDGET_SMS_DAILY_USD, settings.AUTH_OTP_BUDGET_SMS_MONTHLY_USD),
        "whatsapp": (settings.AUTH_OTP_BUDGET_WHATSAPP_DAILY_USD,
                     settings.AUTH_OTP_BUDGET_WHATSAPP_MONTHLY_USD),
        "global": (settings.AUTH_OTP_BUDGET_GLOBAL_DAILY_USD,
                   settings.AUTH_OTP_BUDGET_GLOBAL_MONTHLY_USD),
    }


async def budgets(db: AsyncSession) -> dict:
    out = {k: {"daily_usd": float(d), "monthly_usd": float(m)} for k, (d, m) in _defaults().items()}
    rows = (await db.execute(select(OtpBudget))).scalars().all()
    for row in rows:
        if row.channel in out:
            if row.daily_usd is not None:
                out[row.channel]["daily_usd"] = float(row.daily_usd)
            if row.monthly_usd is not None:
                out[row.channel]["monthly_usd"] = float(row.monthly_usd)
    return out


def provider_default(name: str) -> float:
    table = _table(settings.AUTH_OTP_PROVIDER_DAILY_USD)
    for key in (name.upper(),):
        if key in table:
            return table[key]
    if name in WA_PROVIDERS:
        return float(settings.AUTH_OTP_PROVIDER_DAILY_WHATSAPP_DEFAULT_USD)
    return float(settings.AUTH_OTP_PROVIDER_DAILY_DEFAULT_USD)


async def provider_daily_cap(db: AsyncSession, name: str) -> float:
    row = await db.get(OtpBudget, PROVIDER_PREFIX + name)
    if row is not None and row.daily_usd is not None:
        return float(row.daily_usd)
    return provider_default(name)


async def provider_spent(db: AsyncSession, name: str, since: datetime) -> float:
    value = (await db.execute(select(func.coalesce(func.sum(OtpDelivery.cost_usd), 0)).where(
        OtpDelivery.created_at >= since, OtpDelivery.provider == name))).scalar()
    return float(value or 0)


async def set_budget(db: AsyncSession, channel: str, *, daily_usd: Optional[float],
                     monthly_usd: Optional[float], by=None) -> None:
    if channel not in CHANNELS and not (
            channel.startswith(PROVIDER_PREFIX) and 2 < len(channel) <= 40):
        raise ValueError("unknown channel")
    row = await db.get(OtpBudget, channel)
    if row is None:
        row = OtpBudget(channel=channel)
        db.add(row)
    if daily_usd is not None:
        row.daily_usd = Decimal(str(max(daily_usd, 0)))
    if monthly_usd is not None:
        row.monthly_usd = Decimal(str(max(monthly_usd, 0)))
    row.updated_by = by
    await db.flush()


def _day_start(now: datetime) -> datetime:
    return now.replace(hour=0, minute=0, second=0, microsecond=0)


def _month_start(now: datetime) -> datetime:
    return _day_start(now).replace(day=1)


async def spent(db: AsyncSession, channel: Optional[str], since: datetime) -> float:
    q = select(func.coalesce(func.sum(OtpDelivery.cost_usd), 0)).where(
        OtpDelivery.created_at >= since)
    if channel and channel != "global":
        q = q.where(OtpDelivery.channel == channel)
    value = (await db.execute(q)).scalar()
    return float(value or 0)


async def spend_summary(db: AsyncSession, now: Optional[datetime] = None) -> dict:
    now = now or datetime.now(timezone.utc)
    b = await budgets(db)
    out = {}
    for channel in CHANNELS:
        day = await spent(db, channel, _day_start(now))
        month = await spent(db, channel, _month_start(now))
        out[channel] = {
            "spent_today_usd": round(day, 5),
            "spent_month_usd": round(month, 5),
            **b[channel],
        }
    return out


async def check(db: AsyncSession, channel: str, country: Optional[str],
                now: Optional[datetime] = None, provider: Optional[str] = None,
                ) -> Optional[str]:
    """None when one more message fits every budget, else the scope that is
    full ("sms", "whatsapp", "global" or "p:<provider>")."""
    now = now or datetime.now(timezone.utc)
    est = estimate(channel, country)
    b = await budgets(db)
    for scope in (channel, "global"):
        lim = b.get(scope)
        if not lim:
            continue
        if await spent(db, scope, _day_start(now)) + est > lim["daily_usd"] + 1e-9:
            return scope
        if await spent(db, scope, _month_start(now)) + est > lim["monthly_usd"] + 1e-9:
            return scope
    if provider:
        cap = await provider_daily_cap(db, provider)
        if await provider_spent(db, provider, _day_start(now)) + est > cap + 1e-9:
            return PROVIDER_PREFIX + provider
    return None


async def allowed(db: AsyncSession, channel: str, country: Optional[str],
                  now: Optional[datetime] = None, provider: Optional[str] = None) -> bool:
    return await check(db, channel, country, now, provider) is None


async def once_today(db: AsyncSession, key: str, now: datetime) -> bool:
    """True the first time ``key`` is seen this UTC day (durable across
    workers and restarts: a unique otp_events.dedupe_key)."""
    dedupe = f"{key}:{_day_start(now).date().isoformat()}"[:200]
    try:
        async with db.begin_nested():
            db.add(OtpEvent(kind="budget_alert", detail=key[:200], dedupe_key=dedupe,
                            created_at=now))
    except IntegrityError:
        return False
    return True


async def crossed_warning(db: AsyncSession, channel: str, provider: Optional[str],
                          now: datetime) -> list[tuple[str, float, float]]:
    """Budgets that reached the warning share today, each reported once a
    day: [(scope, spent_today, daily_limit)]."""
    ratio = float(settings.AUTH_OTP_BUDGET_WARN_RATIO or 0.8)
    out = []
    b = await budgets(db)
    scopes = [(channel, None), ("global", None)]
    if provider:
        scopes.append((PROVIDER_PREFIX + provider, provider))
    for scope, prov in scopes:
        if prov:
            limit = await provider_daily_cap(db, prov)
            used = await provider_spent(db, prov, _day_start(now))
        else:
            if scope not in b:
                continue
            limit = b[scope]["daily_usd"]
            used = await spent(db, scope, _day_start(now))
        if limit > 0 and used >= limit * ratio and await once_today(
                db, f"budget_warn:{scope}", now):
            out.append((scope, round(used, 4), round(limit, 4)))
    return out


async def provider_summary(db: AsyncSession, names, now: Optional[datetime] = None) -> dict:
    now = now or datetime.now(timezone.utc)
    return {n: {"spent_today_usd": round(await provider_spent(db, n, _day_start(now)), 5),
                "daily_usd": await provider_daily_cap(db, n)} for n in names}
