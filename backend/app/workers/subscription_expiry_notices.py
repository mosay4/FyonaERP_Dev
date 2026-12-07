"""«Your subscription is about to end» notices (owner, 07-12).

Every few hours: accounts whose paid section ends within 7, 3 or 1 day get
ONE notice per step in the app's notification centre and on the device. An
account with automatic renewal is told the renewal will happen by itself; any
other account is asked to renew. Idempotent: each (section, end date, step)
is written once per user.
"""

from __future__ import annotations

import asyncio
from datetime import datetime, timedelta, timezone

from sqlalchemy import select

from app.core.database import async_session_factory
from app.core.logging import get_logger

logger = get_logger("subscription_expiry_notices")

STEPS = (1, 3, 7)  # days before the end; the smallest step that fits is used
PLAN_AR = {"personal": "الباقة الشخصية", "business": "باقة الأعمال",
           "premium": "باقة الأعمال + الشخصية"}


def step_for(end: datetime, now: datetime):
    """The notice step for an end date, or None when it is not due."""
    left = (end - now).total_seconds()
    if left <= 0:
        return None
    for step in STEPS:
        if left <= step * 86400:
            return step
    return None


def notice_text(plan_key: str, step: int, auto_renew: bool):
    plan = PLAN_AR.get(plan_key, "باقتك")
    when = "غداً" if step == 1 else f"خلال {step} أيام"
    if auto_renew:
        return ("اشتراكك يتجدد قريباً",
                f"{plan} تنتهي {when} وستتجدد تلقائياً من بطاقتك المحفوظة. لا تحتاج أي إجراء.")
    return ("اشتراكك قارب على الانتهاء",
            f"{plan} تنتهي {when}. جدّد اشتراكك الآن حتى لا تتوقف خدماتك.")


async def run_once(now: datetime | None = None) -> int:
    from app.domain.entities.auth_entities import Organization, User
    from app.domain.entities.notification_entities import AppNotification
    from app.domain.entities.payment_entities import StripeSubscription
    from app.domain.services import push_service
    from app.domain.services.section_entitlements import active_subscriptions, aware

    now = now or datetime.now(timezone.utc)
    horizon = now + timedelta(days=max(STEPS), hours=1)
    sent = 0
    async with async_session_factory() as db:
        orgs = (await db.execute(
            select(Organization).where(
                Organization.subscription_end_date.isnot(None),
                Organization.subscription_end_date > now - timedelta(days=1),
                Organization.subscription_end_date <= horizon,
            ).limit(2000))).scalars().all()
        for org in orgs:
            due = []
            for key, value in active_subscriptions(org, now).items():
                end = aware(value.get("end_date"))
                step = step_for(end, now) if end else None
                if key in PLAN_AR and step:
                    due.append((key, end, step))
            if not due:
                continue
            profile = (await db.execute(
                select(StripeSubscription).where(
                    StripeSubscription.organization_id == org.id,
                    StripeSubscription.stripe_subscription_id.isnot(None),
                ).order_by(StripeSubscription.created_at.desc()).limit(1))).scalars().first()
            auto = bool(profile is not None and not profile.cancel_at_period_end
                        and (profile.status or "") in ("active", "trialing"))
            users = (await db.execute(
                select(User).where(User.organization_id == org.id, User.status == "active")
                .limit(50))).scalars().all()
            owners = [u for u in users if (u.role or "") in ("owner", "admin")] or users[:1]
            for key, end, step in due:
                payload = f"/subscription?expiring={key}-{end.date().isoformat()}-{step}"
                title, body = notice_text(key, step, auto)
                for user in owners[:5]:
                    dup = (await db.execute(
                        select(AppNotification.id).where(
                            AppNotification.user_id == user.id,
                            AppNotification.action_payload == payload).limit(1))).first()
                    if dup is not None:
                        continue
                    db.add(AppNotification(
                        organization_id=org.id, user_id=user.id, type="warning",
                        title=title, message=body, action="open_screen", action_payload=payload))
                    await db.commit()
                    sent += 1
                    try:
                        await push_service.notify_user(
                            db, user_id=user.id, title=title, body=body,
                            action="open_screen", action_payload=payload)
                    except Exception as exc:  # noqa: BLE001 - the in-app notice is already saved
                        logger.warning("subscription_expiry_push_failed", error=str(exc))
    return sent


async def scheduler(interval: float = 6 * 3600.0) -> None:
    await asyncio.sleep(240)
    while True:
        try:
            logger.info("subscription_expiry_notices", sent=await run_once())
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # pragma: no cover - keep the loop alive
            logger.warning("subscription_expiry_notices_failed", error=str(exc))
        await asyncio.sleep(interval)
