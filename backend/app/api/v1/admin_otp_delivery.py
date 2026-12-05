"""OTP delivery report for FYONA Control (owner, 05-12).

GET /admin/otp/delivery?hours=24 — per provider + channel + country: sends
and step outcomes (delivered | sent_no_receipt | failed | unknown) with the
top error codes and latency; per challenge: verified, verified after a
fallback step (cycle step ≥ 2) and failed after all steps. Aggregates only:
no phone numbers, no codes, no ids.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from datetime import timedelta
from typing import Optional

from fastapi import APIRouter, Depends, Query
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from ...api.deps import require_admin_perm
from ...api.responses import ok
from ...core.database import get_db
from ...domain.entities.auth2_entities import OtpChallenge, OtpDelivery
from ...domain.services.otp import engine, providers

router = APIRouter(tags=["Admin - OTP delivery"])

_TOP_ERRORS = 5


def _bucket(status: Optional[str], result: Optional[str]) -> str:
    if result in engine.RESULTS:
        return result
    if status in ("delivered", "read"):
        return "delivered"
    if status in ("failed", "skipped"):
        return "failed"
    return "in_flight"


async def delivery_report(db: AsyncSession, hours: int) -> dict:
    now = engine.utcnow()
    since = now - timedelta(hours=hours)
    rows = (await db.execute(
        select(OtpDelivery.provider, OtpDelivery.channel, OtpDelivery.country,
               OtpDelivery.status, OtpDelivery.result, OtpDelivery.error_code,
               func.count(), func.avg(OtpDelivery.latency_ms))
        .where(OtpDelivery.created_at >= since, OtpDelivery.channel.in_(("whatsapp", "sms")))
        .group_by(OtpDelivery.provider, OtpDelivery.channel, OtpDelivery.country,
                  OtpDelivery.status, OtpDelivery.result, OtpDelivery.error_code))).all()
    groups: dict = {}
    errors: dict = defaultdict(Counter)
    lat: dict = defaultdict(lambda: [0.0, 0])
    for provider, channel, country, status, result, error, n, avg_ms in rows:
        key = (provider or "?", channel, (country or "??").upper())
        g = groups.setdefault(key, {
            "provider": key[0], "channel": channel, "country": key[2],
            "sent": 0, "skipped": 0, "delivered": 0, "sent_no_receipt": 0, "failed": 0,
            "unknown": 0, "in_flight": 0})
        n = int(n or 0)
        if status == "skipped":
            g["skipped"] += n  # no provider call (setup / budget)
        else:
            g["sent"] += n
        g[_bucket(status, result)] += n
        if error:
            errors[key][str(error)] += n
        if avg_ms is not None and _bucket(status, result) == "delivered":
            lat[key][0] += float(avg_ms) * n
            lat[key][1] += n
    by_route = []
    for key, g in sorted(groups.items()):
        g["top_errors"] = [{"error_code": e, "count": c}
                           for e, c in errors[key].most_common(_TOP_ERRORS)]
        total, cnt = lat[key]
        g["avg_delivered_latency_ms"] = int(total / cnt) if cnt else None
        by_route.append(g)

    challenges = (await db.execute(
        select(OtpChallenge.id, OtpChallenge.status, OtpChallenge.status_reason,
               OtpChallenge.resend_count, OtpChallenge.purpose)
        .where(OtpChallenge.created_at >= since))).all()
    verified_ids = {cid: rc for cid, st, _r, rc, _p in challenges if st == "verified"}
    after_fallback = 0
    if verified_ids:
        steps = (await db.execute(
            select(OtpDelivery.challenge_id, OtpDelivery.cycle, func.max(OtpDelivery.cycle_step))
            .where(OtpDelivery.created_at >= since - timedelta(hours=1),
                   OtpDelivery.channel.in_(("whatsapp", "sms")),
                   OtpDelivery.cycle_step.is_not(None))
            .group_by(OtpDelivery.challenge_id, OtpDelivery.cycle))).all()
        for cid, cycle, top in steps:
            if cid in verified_ids and (cycle or 0) == (verified_ids[cid] or 0) and (top or 0) >= 2:
                after_fallback += 1
    stopped = Counter(r for _c, st, r, _rc, _p in challenges
                      if st == "failed" and r in engine.CYCLE_STOP_REASONS)
    by_status = Counter(st for _c, st, _r, _rc, _p in challenges)
    return {
        "window_hours": hours,
        "since": since.isoformat(),
        "deliveries": by_route,
        "challenges": {
            "total": len(challenges),
            "verified": len(verified_ids),
            "verified_after_fallback": after_fallback,
            "failed_all_steps": sum(stopped.values()),
            "failed_by_reason": dict(stopped),
            "by_status": dict(by_status),
        },
        "routing": providers.routing_table(),
        "cycle": {"whatsapp_deadline_s": engine.settings.AUTH_OTP_DELIVERY_DEADLINE_SECONDS,
                  "sms_deadline_s": engine.SMS_DEADLINE_SECONDS,
                  "device_wait_s": engine.DEVICE_WAIT_SECONDS,
                  "max_sends_per_code": engine.MAX_SENDS,
                  "plan": list(engine.PLAN_FIXED), "plan_new_device": list(engine.PLAN_CYCLE)},
    }


@router.get("/admin/otp/delivery")
async def otp_delivery(
    hours: int = Query(24, ge=1, le=24 * 31),
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "read")),
):
    return ok(await delivery_report(db, hours))
