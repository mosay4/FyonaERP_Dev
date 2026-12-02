"""Admin center: one overview for both sections, customer search, the
per-customer verification (OTP) center, the maintenance catalog, banner
insights and ad-space pricing.

Data rule: the server holds no Business/Personal user data (it lives on the
devices), so everything here is account metadata (users, organizations,
subscriptions, devices, OTP requests) or aggregate counters.
"""
from __future__ import annotations

import re
import uuid
from collections import Counter
from datetime import date, datetime, timedelta, timezone
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from ...api.deps import require_admin_perm
from ...api.responses import ok
from ...core.database import get_db
from ...domain.entities.auth2_entities import AuthDevice, OtpChallenge, OtpEvent
from ...domain.entities.auth_entities import Organization, User
from ...domain.entities.banner_stat_entities import BannerDailyStat
from ...domain.entities.sale_entities import Branch
from ...domain.services import maintenance_catalog, section_audience
from ...domain.services.admin_settings_service import AdminSettingsService
from ...domain.services.otp.engine import ADMIN_APPROVED, TERMINAL
from ...domain.services.otp.secrets_box import decrypt, mask_e164, phone_hash
from ...domain.services.section_entitlements import subscriptions as org_subscriptions

router = APIRouter(tags=["Admin - Center"])

SECTIONS = ("personal", "business")
PLATFORMS = ("android", "ios", "windows", "web", "other")
KEY_BANNER_PRICING = "banner_pricing"


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _aw(dt: Optional[datetime]) -> Optional[datetime]:
    if dt is None:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def _iso(dt: Optional[datetime]) -> Optional[str]:
    dt = _aw(dt)
    return dt.isoformat() if dt else None


def _norm_section(value: Optional[str]) -> str:
    v = (value or "").strip().lower()
    return v if v in SECTIONS else "personal"


def _norm_platform(value: Optional[str]) -> str:
    v = (value or "").strip().lower()
    return v if v in PLATFORMS else "other"


# ════════════════════════════════════════════════════════════
#  OVERVIEW (Personal + Business)
# ════════════════════════════════════════════════════════════

def _active_packages(org: Organization, now: datetime) -> list[str]:
    return section_audience.active_packages(org, now)


@router.get("/admin/center/overview")
async def center_overview(
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("dashboard", "read")),
):
    now = _now()
    day_ago = now - timedelta(days=1)
    week_ago = now - timedelta(days=7)

    users_total = (await db.execute(select(func.count(User.id)))).scalar() or 0
    by_mode = dict((await db.execute(
        select(User.preferred_usage_mode, func.count(User.id)).group_by(User.preferred_usage_mode)
    )).all())
    new_day = (await db.execute(select(func.count(User.id)).where(User.created_at >= day_ago))).scalar() or 0
    new_week = (await db.execute(select(func.count(User.id)).where(User.created_at >= week_ago))).scalar() or 0
    by_provider = dict((await db.execute(
        select(User.auth_provider, func.count(User.id)).group_by(User.auth_provider)
    )).all())

    orgs = (await db.execute(select(Organization))).scalars().all()
    packages = Counter()
    for org in orgs:
        for key in _active_packages(org, now):
            packages[key] += 1

    branches = (await db.execute(
        select(func.count(Branch.id)).where(or_(Branch.is_active.is_(True), Branch.is_active.is_(None)))
    )).scalar() or 0

    dev_rows = (await db.execute(
        select(AuthDevice.os, AuthDevice.app_version, func.count(AuthDevice.id))
        .where(AuthDevice.revoked_at.is_(None))
        .group_by(AuthDevice.os, AuthDevice.app_version)
    )).all()
    devices_by_os = Counter()
    versions = Counter()
    for os_name, ver, n in dev_rows:
        os_key = (os_name or "other").lower()
        os_key = ("android" if "android" in os_key else "ios" if ("ios" in os_key or "iphone" in os_key)
                  else "windows" if "windows" in os_key else os_key)
        devices_by_os[os_key] += n
        versions[f"{os_key} {ver or '?'}"] += n
    active_devices_day = (await db.execute(
        select(func.count(AuthDevice.id)).where(AuthDevice.revoked_at.is_(None), AuthDevice.last_seen >= day_ago)
    )).scalar() or 0

    otp_rows = dict((await db.execute(
        select(OtpChallenge.status, func.count(OtpChallenge.id))
        .where(OtpChallenge.created_at >= day_ago).group_by(OtpChallenge.status)
    )).all())

    svc = AdminSettingsService(db)
    banners = await svc.list_banners()
    aud = Counter()
    for b in banners:
        if b.get("is_active"):
            aud[(b.get("audience") or "personal")] += 1
    controls = await svc.get_controls()
    maint = controls.get("maintenance") or {}
    disabled = controls.get("disabled_buttons") or {}

    return ok({
        "generated_at": _iso(now),
        "users": {
            "total": users_total,
            "personal": by_mode.get("personal", 0),
            "business": by_mode.get("business", 0),
            "undecided": by_mode.get(None, 0),
            "new_24h": new_day,
            "new_7d": new_week,
            "by_provider": {str(k or "email"): v for k, v in by_provider.items()},
        },
        "organizations": len(orgs),
        "subscriptions": {k: packages.get(k, 0) for k in ("personal", "business", "premium")},
        "branches": branches,
        "devices": {
            "by_os": dict(devices_by_os),
            "active_24h": active_devices_day,
            "top_versions": [{"label": k, "count": v} for k, v in versions.most_common(8)],
        },
        "otp_24h": {
            "total": sum(otp_rows.values()),
            "verified": otp_rows.get("verified", 0),
            "failed": otp_rows.get("failed", 0),
            "expired": otp_rows.get("expired", 0),
            "locked": otp_rows.get("locked", 0),
            "pending": sum(v for k, v in otp_rows.items() if k not in TERMINAL and k != "failed"),
        },
        "banners": {"personal": aud.get("personal", 0), "business": aud.get("business", 0),
                    "both": aud.get("both", 0)},
        "maintenance": {
            "app": bool(maint.get("all")),
            "personal": bool(maint.get("personal")),
            "business": bool(maint.get("business")),
            "stopped_personal": len(disabled.get("personal") or []),
            "stopped_business": len(disabled.get("business") or []),
        },
    })


# ════════════════════════════════════════════════════════════
#  MAINTENANCE CATALOG
# ════════════════════════════════════════════════════════════

@router.get("/admin/maintenance/catalog")
async def maintenance_tree(_=Depends(require_admin_perm("admin_controls", "read"))):
    return ok({"sections": maintenance_catalog.tree()})


# ════════════════════════════════════════════════════════════
#  CUSTOMERS: search + profile
# ════════════════════════════════════════════════════════════

_CODE_RE = re.compile(r"^[A-Za-z0-9]{6}$")


def _search_kind(q: str, by: str) -> str:
    if by in ("code", "phone", "email", "name"):
        return by
    if "@" in q:
        return "email"
    digits = re.sub(r"\D", "", q)
    if _CODE_RE.match(q) and not (q.isdigit() and len(q) > 6):
        return "code_or_phone" if q.isdigit() else "code"
    if len(digits) >= 5 and len(digits) >= len(q.replace(" ", "").replace("+", "")) - 1:
        return "phone"
    return "name"


def _customer_row(u: User, now: datetime) -> dict:
    org = getattr(u, "organization", None)
    return {
        "id": str(u.id),
        "fyona_id": u.public_code,
        "full_name": u.full_name,
        # Phone sign-ups get an internal placeholder address; don't show it.
        "email": None if (u.email or "").endswith(".invalid") else u.email,
        "phone": u.phone_e164 or u.phone,
        "auth_provider": u.auth_provider or "email",
        "usage_mode": u.preferred_usage_mode,
        "status": u.status,
        "created_at": _iso(u.created_at),
        "last_login_at": _iso(u.last_login_at),
        "organization": ({"id": str(org.id), "name": org.name} if org else None),
        "packages": _active_packages(org, now) if org else [],
    }


@router.get("/admin/customers/search")
async def search_customers(
    q: str = Query("", max_length=120),
    by: str = Query("auto"),
    page: int = Query(1, ge=1),
    per_page: int = Query(25, ge=1, le=100),
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "read")),
):
    from sqlalchemy.orm import selectinload

    q = (q or "").strip()
    # Customers only: platform staff accounts are managed under «الموظفون».
    query = select(User).options(selectinload(User.organization)).where(
        User.is_platform_admin.is_not(True))
    kind = "all"
    if q:
        kind = _search_kind(q, by)
        digits = re.sub(r"\D", "", q)
        conds = []
        if kind in ("code", "code_or_phone"):
            conds.append(func.upper(User.public_code) == q.upper())
        if kind in ("phone", "code_or_phone") and digits:
            like = f"%{digits}%"
            conds += [User.phone_e164.like(like), User.phone_lookup_digits.like(like),
                      User.phone_national_digits.like(like), User.phone.like(like)]
        if kind == "email":
            conds.append(User.email.ilike(f"%{q}%"))
        if kind == "name":
            conds += [User.full_name.ilike(f"%{q}%"), User.email.ilike(f"%{q}%")]
        query = query.where(or_(*conds))
    total = (await db.execute(select(func.count()).select_from(query.subquery()))).scalar() or 0
    rows = (await db.execute(
        query.order_by(User.created_at.desc()).offset((page - 1) * per_page).limit(per_page)
    )).scalars().all()
    now = _now()
    return ok({
        "kind": kind,
        "total": total,
        "page": page,
        "per_page": per_page,
        "customers": [_customer_row(u, now) for u in rows],
    })


async def _user_or_404(db: AsyncSession, user_id: str) -> User:
    from sqlalchemy.orm import selectinload
    try:
        uid = uuid.UUID(str(user_id))
    except ValueError:
        raise HTTPException(status_code=404, detail="العميل غير موجود")
    user = (await db.execute(
        select(User).options(selectinload(User.organization)).where(User.id == uid)
    )).scalar_one_or_none()
    if user is None:
        raise HTTPException(status_code=404, detail="العميل غير موجود")
    return user


@router.get("/admin/customers/{user_id}")
async def customer_profile(
    user_id: str,
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "read")),
):
    user = await _user_or_404(db, user_id)
    now = _now()
    org = user.organization
    subs = {}
    if org is not None:
        try:
            for key, sub in (org_subscriptions(org) or {}).items():
                subs[key] = {k: (v.isoformat() if isinstance(v, (datetime, date)) else v)
                             for k, v in dict(sub).items()}
        except Exception:
            subs = {}
    devices = (await db.execute(
        select(AuthDevice).where(AuthDevice.user_id == user.id).order_by(AuthDevice.last_seen.desc().nullslast())
    )).scalars().all()
    branches = 0
    if org is not None:
        branches = (await db.execute(
            select(func.count(Branch.id)).where(Branch.organization_id == org.id)
        )).scalar() or 0
    live = await _live_otp_count(db, user)
    return ok({
        **_customer_row(user, now),
        "email_verified": bool(user.email_verified),
        "phone_verified_at": _iso(user.phone_verified_at),
        "language": user.preferred_language,
        "subscriptions": subs,
        "branches": branches,
        "live_otp": live,
        "devices": [{
            "id": str(d.id),
            "name": d.custom_name or d.name or d.model,
            "model": d.model,
            "os": d.os,
            "os_version": d.os_version,
            "app_version": d.app_version,
            "is_primary": bool(d.is_primary),
            "trusted": bool(d.trusted),
            "revoked": d.revoked_at is not None,
            "last_seen": _iso(d.last_seen),
        } for d in devices],
    })


# ════════════════════════════════════════════════════════════
#  VERIFICATION CENTER (OTP)
# ════════════════════════════════════════════════════════════

_PURPOSE_AR = {
    "signup": "إنشاء حساب",
    "phone_change": "تغيير رقم الجوال",
    "new_device": "جهاز جديد",
    "password_reset": "استعادة كلمة المرور",
}


def _is_live(ch: OtpChallenge, now: datetime) -> bool:
    return (ch.status not in TERMINAL and ch.status_reason != "denied"
            and ch.code_enc is not None and (_aw(ch.expires_at) or now) > now)


def _delivery_state(ch: OtpChallenge) -> str:
    if ch.status == "verified":
        return "verified"
    if ch.status in ("delivered", "read") or ch.wa_status in ("delivered", "read") or ch.sms_status == "delivered":
        return "delivered"
    if ch.status == "failed" or (ch.wa_status == "failed" and ch.sms_status in (None, "failed")):
        return "failed"
    return ch.status or "queued"


def _otp_row(ch: OtpChallenge, now: datetime, *, with_phone: bool = False) -> dict:
    row = {
        "id": str(ch.id),
        "purpose": ch.purpose,
        "purpose_ar": _PURPOSE_AR.get(ch.purpose, ch.purpose),
        "channel": ch.channel,
        "status": ch.status,
        "delivery": _delivery_state(ch),
        "whatsapp": ch.wa_status,
        "whatsapp_error": ch.wa_error_code,
        "sms": ch.sms_status,
        "sms_sent": bool(ch.sms_sent),
        "attempts": ch.attempts,
        "max_attempts": ch.max_attempts,
        "resends": ch.resend_count,
        "live": _is_live(ch, now),
        "created_at": _iso(ch.created_at),
        "last_sent_at": _iso(ch.last_sent_at),
        "expires_at": _iso(ch.expires_at),
        "verified_at": _iso(ch.verified_at),
        "user_id": str(ch.user_id) if ch.user_id else None,
    }
    if with_phone:
        row["phone"] = mask_e164(decrypt(ch.target_enc)) if ch.target_enc else None
    return row


def _user_otp_filter(user: User):
    conds = [OtpChallenge.user_id == user.id]
    ph = phone_hash(user.phone_e164) if user.phone_e164 else None
    if ph:
        conds.append(OtpChallenge.phone_hash == ph)
    return or_(*conds)


async def _live_otp_count(db: AsyncSession, user: User) -> int:
    now = _now()
    rows = (await db.execute(
        select(OtpChallenge).where(_user_otp_filter(user), OtpChallenge.expires_at > now)
    )).scalars().all()
    return sum(1 for ch in rows if _is_live(ch, now))


@router.get("/admin/customers/{user_id}/otp")
async def customer_otp(
    user_id: str,
    limit: int = Query(50, ge=1, le=200),
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "read")),
):
    user = await _user_or_404(db, user_id)
    now = _now()
    rows = (await db.execute(
        select(OtpChallenge).where(_user_otp_filter(user))
        .order_by(OtpChallenge.created_at.desc()).limit(limit)
    )).scalars().all()
    return ok({"customer": {"id": str(user.id), "full_name": user.full_name,
                            "phone": user.phone_e164 or user.phone},
               "requests": [_otp_row(ch, now) for ch in rows]})


@router.post("/admin/otp/{challenge_id}/reveal")
async def reveal_otp(
    challenge_id: str,
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "update")),
):
    """Show a live code so support can read it to the customer when WhatsApp
    and SMS both failed. Every reveal is recorded on the request."""
    try:
        cid = uuid.UUID(challenge_id)
    except ValueError:
        raise HTTPException(status_code=404, detail="الطلب غير موجود")
    ch = (await db.execute(select(OtpChallenge).where(OtpChallenge.id == cid))).scalar_one_or_none()
    if ch is None:
        raise HTTPException(status_code=404, detail="الطلب غير موجود")
    now = _now()
    if not _is_live(ch, now):
        raise HTTPException(status_code=410, detail="انتهت صلاحية هذا الكود أو تم استخدامه — اطلب من العميل طلب كود جديد")
    code = decrypt(ch.code_enc)
    if not code:
        raise HTTPException(status_code=410, detail="الكود غير متاح")
    db.add(OtpEvent(challenge_id=ch.id, kind="admin_revealed", channel="admin",
                    detail="code shown in the admin verification center"))
    await db.commit()
    return ok({"id": str(ch.id), "code": code, "expires_at": _iso(ch.expires_at),
               "seconds_left": max(int((_aw(ch.expires_at) - now).total_seconds()), 0),
               "purpose": ch.purpose, "purpose_ar": _PURPOSE_AR.get(ch.purpose, ch.purpose),
               "attempts_left": max((ch.max_attempts or 5) - (ch.attempts or 0), 0)})


@router.post("/admin/customers/{user_id}/activate")
async def activate_customer(
    user_id: str,
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("admin_users", "update")),
):
    """«تفعيل الحساب» from the customer's file (owner, 02-12): approves the
    customer's waiting verification codes so the app completes by itself
    (the user enters nothing), and activates a stopped/pending account.
    Every approval is recorded on the request."""
    user = await _user_or_404(db, user_id)
    now = _now()
    rows = (await db.execute(
        select(OtpChallenge).where(_user_otp_filter(user), OtpChallenge.expires_at > now)
    )).scalars().all()
    approved = 0
    for ch in rows:
        if not _is_live(ch, now):
            continue
        already = await db.scalar(select(OtpEvent.id).where(
            OtpEvent.challenge_id == ch.id, OtpEvent.kind == ADMIN_APPROVED).limit(1))
        if already is None:
            db.add(OtpEvent(challenge_id=ch.id, kind=ADMIN_APPROVED, channel="admin",
                            detail="approved from the customer file in the admin panel"))
        approved += 1
    activated = False
    # Only an account still waiting for activation; one the team stopped on
    # purpose (suspended/blocked) is not reopened by this button.
    if (user.status or "active") in ("pending", "inactive", "unverified"):
        user.status = "active"
        activated = True
    await db.commit()
    return ok({"approved": approved, "activated": activated,
               "status": user.status or "active"})


# ════════════════════════════════════════════════════════════
#  BANNERS: daily counters, insights, pricing
# ════════════════════════════════════════════════════════════

async def record_banner_daily(db: AsyncSession, banner_id: str, kind: str,
                              section: Optional[str], platform: Optional[str],
                              seconds: int = 0) -> None:
    """Add one event to today's row (PostgreSQL upsert; portable fallback)."""
    sec, plat = _norm_section(section), _norm_platform(platform)
    day = _now().date()
    views = 1 if kind == "view" else 0
    clicks = 1 if kind == "click" else 0
    watch = max(min(int(seconds or 0), 3600), 0) if kind == "watch" else 0
    if not (views or clicks or watch):
        return
    bid = str(banner_id)[:64]
    try:
        if db.get_bind().dialect.name == "postgresql":
            from sqlalchemy.dialects.postgresql import insert
            stmt = insert(BannerDailyStat).values(
                id=uuid.uuid4(), banner_id=bid, day=day, section=sec, platform=plat,
                views=views, clicks=clicks, watch_seconds=watch,
            ).on_conflict_do_update(
                constraint="uq_banner_daily_stats_key",
                set_={
                    "views": BannerDailyStat.views + views,
                    "clicks": BannerDailyStat.clicks + clicks,
                    "watch_seconds": BannerDailyStat.watch_seconds + watch,
                },
            )
            await db.execute(stmt)
        else:
            row = (await db.execute(select(BannerDailyStat).where(
                BannerDailyStat.banner_id == bid, BannerDailyStat.day == day,
                BannerDailyStat.section == sec, BannerDailyStat.platform == plat,
            ))).scalar_one_or_none()
            if row is None:
                db.add(BannerDailyStat(banner_id=bid, day=day, section=sec, platform=plat,
                                       views=views, clicks=clicks, watch_seconds=watch))
            else:
                row.views += views
                row.clicks += clicks
                row.watch_seconds += watch
        await db.commit()
    except Exception:
        await db.rollback()


class BannerPricing(BaseModel):
    currency: str = Field("USD", max_length=8)
    cpm: float = Field(0, ge=0)            # price per 1,000 views
    cpc: float = Field(0, ge=0)            # price per click
    per_day: float = Field(0, ge=0)        # fixed daily rent of the slot
    business_factor: float = Field(1.0, ge=0)   # multiplier for the Business audience
    both_factor: float = Field(1.0, ge=0)       # multiplier when shown in both sections


_DEFAULT_PRICING = BannerPricing().model_dump()


@router.get("/admin/banners-pricing")
async def get_banner_pricing(db: AsyncSession = Depends(get_db),
                             _=Depends(require_admin_perm("banners", "read"))):
    stored = await AdminSettingsService(db)._get_json(KEY_BANNER_PRICING, {}) or {}
    return ok({**_DEFAULT_PRICING, **stored})


@router.put("/admin/banners-pricing")
async def put_banner_pricing(body: BannerPricing, db: AsyncSession = Depends(get_db),
                             _=Depends(require_admin_perm("banners", "update"))):
    data = body.model_dump()
    data["currency"] = data["currency"].upper()
    await AdminSettingsService(db)._set_json(KEY_BANNER_PRICING, data)
    return ok(data)


@router.get("/admin/banners/{banner_id}/insights")
async def banner_insights(
    banner_id: str,
    days: int = Query(30, ge=1, le=365),
    db: AsyncSession = Depends(get_db),
    _=Depends(require_admin_perm("banners", "read")),
):
    svc = AdminSettingsService(db)
    banner = await svc.get_banner(banner_id)
    if banner is None:
        raise HTTPException(status_code=404, detail="اللافتة غير موجودة")
    since = _now().date() - timedelta(days=days - 1)
    rows = (await db.execute(select(BannerDailyStat).where(
        BannerDailyStat.banner_id == str(banner_id), BannerDailyStat.day >= since,
    ))).scalars().all()
    series = {}
    by_section = {s: {"views": 0, "clicks": 0, "watch_seconds": 0} for s in SECTIONS}
    by_platform = Counter()
    for r in rows:
        d = series.setdefault(r.day.isoformat(), {"day": r.day.isoformat(), "views": 0, "clicks": 0,
                                                  "watch_seconds": 0, "personal": 0, "business": 0})
        d["views"] += r.views
        d["clicks"] += r.clicks
        d["watch_seconds"] += r.watch_seconds
        d[r.section if r.section in SECTIONS else "personal"] += r.views
        sec = by_section.setdefault(r.section, {"views": 0, "clicks": 0, "watch_seconds": 0})
        sec["views"] += r.views
        sec["clicks"] += r.clicks
        sec["watch_seconds"] += r.watch_seconds
        by_platform[r.platform] += r.views
    days_list = []
    cur = since
    today = _now().date()
    while cur <= today:
        days_list.append(series.get(cur.isoformat(), {"day": cur.isoformat(), "views": 0, "clicks": 0,
                                                       "watch_seconds": 0, "personal": 0, "business": 0}))
        cur += timedelta(days=1)
    views = sum(d["views"] for d in days_list)
    clicks = sum(d["clicks"] for d in days_list)
    watch = sum(d["watch_seconds"] for d in days_list)
    active_days = sum(1 for d in days_list if d["views"] > 0)

    pricing = {**_DEFAULT_PRICING, **(await svc._get_json(KEY_BANNER_PRICING, {}) or {})}
    audience = (banner.get("audience") or "personal")
    factor = (pricing["business_factor"] if audience == "business"
              else pricing["both_factor"] if audience == "both" else 1.0)
    by_views = views / 1000.0 * pricing["cpm"] * factor
    by_clicks = clicks * pricing["cpc"] * factor
    by_days = days * pricing["per_day"] * factor
    return ok({
        "banner": {"id": banner["id"], "title": banner.get("title_key") or banner.get("text"),
                   "audience": audience, "is_active": banner.get("is_active")},
        "days": days,
        "totals": {
            "views": views, "clicks": clicks, "watch_seconds": watch,
            "ctr": round(clicks / views * 100, 2) if views else 0.0,
            "avg_daily_views": round(views / days, 1),
            "active_days": active_days,
            "lifetime_views": int(banner.get("view_count") or 0),
            "lifetime_clicks": int(banner.get("click_count") or 0),
            "lifetime_watch_seconds": int(banner.get("watch_seconds") or 0),
        },
        "by_section": by_section,
        "by_platform": dict(by_platform),
        "series": days_list,
        "pricing": pricing,
        "estimate": {
            "currency": pricing["currency"],
            "by_views": round(by_views, 2),
            "by_clicks": round(by_clicks, 2),
            "by_days": round(by_days, 2),
            "factor": factor,
        },
    })
