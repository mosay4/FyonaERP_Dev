"""Computer (Windows) edition — the «Merchant subscription» (owner, 11-12).

The computer app is the same Flutter code with ONE difference: what opens it.

* The computer has the Business section only — no Personal section at all.
* It opens with its own subscription, «اشتراك التاجر» / «Merchant
  subscription», priced by the administration (controls key ``desktop``).
  A phone subscription (Personal, Business or both) never opens a computer:
  the same account must subscribe to the computer plan.
* An employee works on a computer in a merchant's workspace when the
  merchant OR the employee has the computer plan. A merchant on a phone-only
  plan cannot invite an employee who uses a computer.
* Every computer is verified once by a code to the account's number before it
  enters a workspace (after subscribing, or after joining by an invitation).
* The administration may open a separate computer trial (days of its choice).

Stored inside ``organizations.section_subscriptions`` under keys the phone
sections never read: ``desktop`` (the paid period) and ``desktop_trial`` (the
one trial an account may use). Phone requests are answered exactly as before.
"""
from __future__ import annotations

import copy
import time
from contextvars import ContextVar
from datetime import datetime, timedelta, timezone
from typing import Any, Optional

PLAN_KEY = "desktop"
TRIAL_KEY = "desktop_trial"
DESKTOP_KEYS = frozenset({PLAN_KEY, TRIAL_KEY})
# The platform the apps send in X-Device-Platform (Dart Platform.operatingSystem).
DESKTOP_PLATFORMS = frozenset({"windows", "linux", "macos"})
CURRENCIES = ("USD", "SAR", "EUR", "AED", "YER_NEW", "YER_OLD", "EGP", "KWD",
              "QAR", "BHD", "OMR", "TRY")

DEFAULT_CONFIG: dict[str, Any] = {
    # Selling the computer plan (off = the page shows «not available now»).
    "enabled": True,
    "name_ar": "اشتراك التاجر",
    "name_en": "Merchant Subscription",
    "price": 120.0,
    "currency": "USD",
    "duration_days": 365,
    "features_ar": [
        "قسم الأعمال كاملاً على الكمبيوتر",
        "جلسات فواتير متعددة في نفس الوقت",
        "اختصارات لوحة المفاتيح",
        "يعمل بالإنترنت وبدون إنترنت مع المزامنة",
        "توظيف موظفين على أجهزة الكمبيوتر",
    ],
    "features_en": [
        "The full Business section on the computer",
        "Several invoice sessions at the same time",
        "Keyboard shortcuts",
        "Works online and offline with sync",
        "Employees on computers",
    ],
    # A separate computer trial (owner: «الخطة التجريبية للكمبيوتر بشكل مستقل»).
    "trial": {"enabled": False, "days": 7},
}

MAX_TEXT = 80
MAX_FEATURES = 8


def is_desktop_platform(value: Optional[str]) -> bool:
    return (value or "").strip().lower() in DESKTOP_PLATFORMS


def is_desktop_request(request) -> bool:
    if request is None:
        return False
    try:
        return is_desktop_platform(request.headers.get("X-Device-Platform"))
    except Exception:  # noqa: BLE001 - a missing header is a phone
        return False


def is_desktop_os(value: Optional[str]) -> bool:
    """An auth device's ``os`` names a computer (Windows/Linux/macOS)."""
    return (value or "").strip().lower() in DESKTOP_PLATFORMS


# ── Configuration (admin) ──

def merged(stored: Any) -> dict:
    """Defaults + what the administration saved (always complete)."""
    out = copy.deepcopy(DEFAULT_CONFIG)
    stored = stored if isinstance(stored, dict) else {}
    for key in ("enabled",):
        if isinstance(stored.get(key), bool):
            out[key] = stored[key]
    for key in ("name_ar", "name_en"):
        value = stored.get(key)
        if isinstance(value, str) and value.strip():
            out[key] = value.strip()[:MAX_TEXT]
    price = stored.get("price")
    if isinstance(price, (int, float)) and not isinstance(price, bool) and price >= 0:
        out["price"] = round(float(price), 2)
    if stored.get("currency") in CURRENCIES:
        out["currency"] = stored["currency"]
    days = stored.get("duration_days")
    if isinstance(days, int) and not isinstance(days, bool) and 1 <= days <= 3650:
        out["duration_days"] = days
    for key in ("features_ar", "features_en"):
        value = stored.get(key)
        if isinstance(value, list):
            items = [str(v).strip()[:MAX_TEXT] for v in value if str(v).strip()]
            out[key] = items[:MAX_FEATURES]
    trial = stored.get("trial") if isinstance(stored.get("trial"), dict) else {}
    if isinstance(trial.get("enabled"), bool):
        out["trial"]["enabled"] = trial["enabled"]
    tdays = trial.get("days")
    if isinstance(tdays, int) and not isinstance(tdays, bool) and 1 <= tdays <= 90:
        out["trial"]["days"] = tdays
    return out


def clean_update(body: Any) -> dict:
    """Validate an admin update; raises ValueError with an Arabic message."""
    if not isinstance(body, dict):
        raise ValueError("إعدادات نسخة الكمبيوتر غير صالحة")
    out: dict[str, Any] = {}
    if "enabled" in body:
        if not isinstance(body["enabled"], bool):
            raise ValueError("قيمة تشغيل البيع غير صالحة")
        out["enabled"] = body["enabled"]
    for key in ("name_ar", "name_en"):
        if key in body:
            value = body[key]
            if not isinstance(value, str) or not value.strip() or len(value.strip()) > MAX_TEXT:
                raise ValueError("اسم الباقة مطلوب (حتى 80 حرفاً)")
            out[key] = value.strip()
    if "price" in body:
        price = body["price"]
        if isinstance(price, str):
            try:
                price = float(price.replace(",", "."))
            except ValueError:
                raise ValueError("السعر غير صالح") from None
        if isinstance(price, bool) or not isinstance(price, (int, float)) or price < 0 or price > 1_000_000:
            raise ValueError("السعر غير صالح")
        out["price"] = round(float(price), 2)
    if "currency" in body:
        if body["currency"] not in CURRENCIES:
            raise ValueError("العملة غير مدعومة")
        out["currency"] = body["currency"]
    if "duration_days" in body:
        days = body["duration_days"]
        if isinstance(days, bool) or not isinstance(days, int) or not 1 <= days <= 3650:
            raise ValueError("مدة الاشتراك بين 1 و 3650 يوماً")
        out["duration_days"] = days
    for key in ("features_ar", "features_en"):
        if key in body:
            value = body[key]
            if not isinstance(value, list) or len(value) > MAX_FEATURES:
                raise ValueError("المزايا قائمة حتى 8 أسطر")
            out[key] = [str(v).strip()[:MAX_TEXT] for v in value if str(v).strip()]
    if "trial" in body:
        trial = body["trial"]
        if not isinstance(trial, dict):
            raise ValueError("إعدادات التجربة غير صالحة")
        t: dict[str, Any] = {}
        if "enabled" in trial:
            if not isinstance(trial["enabled"], bool):
                raise ValueError("قيمة تشغيل التجربة غير صالحة")
            t["enabled"] = trial["enabled"]
        if "days" in trial:
            d = trial["days"]
            if isinstance(d, bool) or not isinstance(d, int) or not 1 <= d <= 90:
                raise ValueError("أيام التجربة بين 1 و 90")
            t["days"] = d
        out["trial"] = t
    return out


def apply(stored: Any, update: dict) -> dict:
    current = copy.deepcopy(stored) if isinstance(stored, dict) else {}
    for key, value in update.items():
        if key == "trial":
            trial = dict(current.get("trial") or {})
            trial.update(value)
            current["trial"] = trial
        else:
            current[key] = value
    return current


# ── Entitlement ──

def _aware(value):
    if isinstance(value, str):
        try:
            value = datetime.fromisoformat(value)
        except ValueError:
            return None
    if value is not None and value.tzinfo is None:
        value = value.replace(tzinfo=timezone.utc)
    return value


def _entries(org) -> dict:
    from .section_entitlements import subscriptions
    return subscriptions(org) if org is not None else {}


def paid_entry(org, now=None) -> Optional[dict]:
    now = now or datetime.now(timezone.utc)
    entry = _entries(org).get(PLAN_KEY)
    if not isinstance(entry, dict) or entry.get("status") != "active":
        return None
    end = _aware(entry.get("end_date"))
    return entry if end is not None and end > now else None


def plan_entry(org) -> dict:
    """The stored computer-plan entry, active or not ({} when none)."""
    entry = _entries(org).get(PLAN_KEY)
    return dict(entry) if isinstance(entry, dict) else {}


def _set_plan_fields(org, **fields) -> None:
    entries = _entries(org)
    entry = dict(entries.get(PLAN_KEY) or {})
    for key, value in fields.items():
        if value is None:
            entry.pop(key, None)
        else:
            entry[key] = value
    entries[PLAN_KEY] = entry
    org.section_subscriptions = entries


def set_auto_renew(org, subscription_id: Optional[str]) -> None:
    """The Stripe subscription that renews the computer plan by card."""
    _set_plan_fields(org, stripe_subscription_id=subscription_id)


def note_invoice(org, invoice_id: Optional[str]) -> None:
    _set_plan_fields(org, last_invoice=invoice_id)


def trial_entry(org, cfg: dict, now=None) -> Optional[dict]:
    """The running computer trial — only while the administration keeps the
    computer trial switched on (switching it off closes running trials, the
    same rule as the phone trial)."""
    now = now or datetime.now(timezone.utc)
    if not cfg.get("trial", {}).get("enabled"):
        return None
    entry = _entries(org).get(TRIAL_KEY)
    if not isinstance(entry, dict):
        return None
    end = _aware(entry.get("end_date"))
    return entry if end is not None and end > now else None


def access(org, cfg: dict, now=None) -> dict:
    """The account's own computer access."""
    now = now or datetime.now(timezone.utc)
    paid = paid_entry(org, now)
    trial = None if paid else trial_entry(org, cfg, now)
    used_trial = isinstance(_entries(org).get(TRIAL_KEY), dict)
    entry = paid or trial
    return {
        "active": entry is not None,
        "plan": PLAN_KEY if paid else ("trial" if trial else None),
        "start_date": entry.get("start_date") if entry else None,
        "end_date": entry.get("end_date") if entry else None,
        "trial_available": bool(not paid and not used_trial and cfg.get("trial", {}).get("enabled")),
        "trial_used": used_trial,
    }


def is_active(org, cfg: dict, now=None) -> bool:
    return access(org, cfg, now)["active"]


def activate(org, days: int, *, now=None, device_id: Optional[str] = None):
    """Open (or renew from its unexpired end) the paid computer period."""
    if days is None or days <= 0:
        raise ValueError("A positive subscription duration is required")
    now = now or datetime.now(timezone.utc)
    entries = _entries(org)
    current = paid_entry(org, now)
    start = _aware(current.get("start_date")) if current else now
    base = _aware(current["end_date"]) if current else now
    end = (base or now) + timedelta(days=days)
    value = {"status": "active", "start_date": (start or now).isoformat(), "end_date": end.isoformat()}
    if device_id:
        value["device_id"] = str(device_id)[:64]
    elif current and current.get("device_id"):
        value["device_id"] = current["device_id"]
    # The card renewal survives a renewal (or a lapse just before Stripe's
    # renewal charge lands).
    raw = plan_entry(org)
    for key in ("stripe_subscription_id", "last_invoice"):
        if raw.get(key):
            value[key] = raw[key]
    entries[PLAN_KEY] = value
    # Only the computer key changes; the phone sections' projection fields
    # (subscription_plan/status/dates) stay exactly as they were.
    org.section_subscriptions = entries
    return start, end


def start_trial(org, cfg: dict, *, now=None, device_id: Optional[str] = None):
    now = now or datetime.now(timezone.utc)
    state = access(org, cfg, now)
    if not state["trial_available"]:
        raise ValueError("التجربة غير متاحة لهذا الحساب")
    entries = _entries(org)
    end = now + timedelta(days=int(cfg["trial"]["days"]))
    entries[TRIAL_KEY] = {"status": "active", "start_date": now.isoformat(),
                          "end_date": end.isoformat(),
                          **({"device_id": str(device_id)[:64]} if device_id else {})}
    org.section_subscriptions = entries
    return now, end


def cancel(org, *, now=None):
    now = now or datetime.now(timezone.utc)
    entries = _entries(org)
    for key in DESKTOP_KEYS:
        if isinstance(entries.get(key), dict) and entries[key].get("status") == "active":
            entries[key] = {**entries[key], "status": "cancelled", "cancelled_at": now.isoformat()}
    org.section_subscriptions = entries


# ── What a computer sees ──

def project_status(result: dict, org, cfg: dict, *, pending: Optional[dict] = None,
                   last_rejected: Optional[dict] = None, now=None) -> dict:
    """The subscription status a COMPUTER receives: Business = the computer
    plan, Personal never open, plus the plan the page shows."""
    now = now or datetime.now(timezone.utc)
    state = access(org, cfg, now)
    out = dict(result)
    sections = dict(out.get("sections") or {})
    sections["personal"] = {"active": False, "plan": None, "end_date": None,
                            "unavailable": "desktop"}
    sections["business"] = {"active": state["active"], "plan": state["plan"],
                            "end_date": state["end_date"]}
    out["sections"] = sections
    out["default_section"] = "business"
    if state["active"]:
        out.update(status="trial" if state["plan"] == "trial" else "active",
                   is_trial=state["plan"] == "trial", plan_name=PLAN_KEY,
                   start_date=state["start_date"], end_date=state["end_date"])
    else:
        # Never «pending»: a pending computer request is shown on the computer
        # plan page itself (the phone's waiting gate is not used here).
        ended = isinstance(_entries(org).get(PLAN_KEY), dict) or state["trial_used"]
        out.update(status="expired" if ended else "none", is_trial=False,
                   plan_name=None, start_date=None, end_date=None)
    out["edition"] = "desktop"
    out["desktop"] = {
        **state,
        "pending_request": pending,
        "last_rejected": last_rejected,
        "plan": public_plan(cfg),
    }
    return out


def public_plan(cfg: dict) -> dict:
    return {
        "key": PLAN_KEY,
        "enabled": bool(cfg.get("enabled", True)),
        "name_ar": cfg["name_ar"], "name_en": cfg["name_en"],
        "price": cfg["price"], "currency": cfg["currency"],
        "duration_days": cfg["duration_days"],
        "features_ar": cfg["features_ar"], "features_en": cfg["features_en"],
        "trial": {"enabled": bool(cfg["trial"]["enabled"]), "days": cfg["trial"]["days"]},
    }


_CACHE: dict[str, Any] = {"cfg": None, "at": 0.0}
_PLATFORM: ContextVar[Optional[str]] = ContextVar("fyona_request_platform", default=None)


async def load_config(db) -> dict:
    from .admin_settings_service import AdminSettingsService
    try:
        controls = await AdminSettingsService(db).get_controls()
    except Exception:  # noqa: BLE001 - defaults keep the computer usable
        controls = {}
    cfg = merged(controls.get("desktop"))
    _CACHE.update(cfg=cfg, at=time.monotonic())
    return cfg


def cached_config() -> dict:
    """Last configuration read by this process (sync callers)."""
    return _CACHE["cfg"] or merged(None)


def mark_request(request) -> None:
    """Remember the calling platform for this request (sync checks below)."""
    try:
        _PLATFORM.set((request.headers.get("X-Device-Platform") or "").strip().lower() or None)
    except Exception:  # noqa: BLE001
        pass


def current_is_desktop() -> bool:
    return is_desktop_platform(_PLATFORM.get())


async def require_workspace(db, *, user_id, own_org_id, target_org_id, device_id) -> None:
    """Every Business data request from a computer (deps.get_current_org_id):
    own store → the computer plan; a merchant's store → the merchant's or the
    employee's computer plan; and a verified computer in both cases."""
    from fastapi import HTTPException
    from ..entities.auth_entities import Organization, User

    cfg = await load_config(db)
    org = await db.get(Organization, target_org_id)
    if str(target_org_id) == str(own_org_id):
        if org is None or not is_active(org, cfg):
            raise HTTPException(status_code=403, detail=DESKTOP_REQUIRED)
    else:
        user = await db.get(User, user_id)
        if not await workspace_allowed(db, merchant_org=org, user=user, cfg=cfg):
            raise HTTPException(status_code=403, detail=WORKSPACE_NEEDS_PLAN)
    if not await device_verified(db, user_id, device_id):
        raise HTTPException(status_code=403, detail=DEVICE_NOT_VERIFIED)


async def requests_state(db, org_id) -> tuple[Optional[dict], Optional[dict]]:
    """(pending computer request, last rejected one) for the plan page."""
    from sqlalchemy import select
    from ..entities.admin_entities import SubscriptionRequest

    rows = (await db.execute(select(SubscriptionRequest).where(
        SubscriptionRequest.organization_id == org_id,
        SubscriptionRequest.plan_name == PLAN_KEY,
    ).order_by(SubscriptionRequest.created_at.desc()).limit(3))).scalars().all()
    pending = rejected = None
    for row in rows:
        view = {"id": str(row.id), "status": row.status,
                "amount": float(row.amount) if row.amount is not None else None,
                "currency": row.currency,
                "created_at": row.created_at.isoformat() if row.created_at else None}
        if row.status == "pending" and pending is None:
            pending = view
        elif row.status == "rejected" and rejected is None and pending is None:
            rejected = {**view, "reason": getattr(row, "rejection_reason", None)}
        if row.status in ("approved",) and pending is None:
            break
    return pending, rejected


# ── Employees on computers ──

async def user_uses_computer(db, user_id) -> bool:
    """The account has a trusted computer install (the employee «uses a
    computer» — owner 11-12)."""
    from sqlalchemy import select
    from ..entities.auth2_entities import AuthDevice

    rows = (await db.execute(select(AuthDevice.os).where(
        AuthDevice.user_id == user_id, AuthDevice.revoked_at.is_(None)))).scalars().all()
    return any(is_desktop_os(os) for os in rows)


async def workspace_allowed(db, *, merchant_org, user, cfg: dict, now=None) -> bool:
    """A computer may work in ``merchant_org``: the merchant OR the user has
    the computer plan (a trial counts while it runs)."""
    if merchant_org is not None and is_active(merchant_org, cfg, now):
        return True
    if user is None or user.organization_id is None:
        return False
    from ..entities.auth_entities import Organization
    own = await db.get(Organization, user.organization_id)
    return own is not None and is_active(own, cfg, now)


DESKTOP_REQUIRED = {
    "code": "desktop_subscription_required",
    "message": "نسخة الكمبيوتر تعمل باشتراك التاجر الخاص بالكمبيوتر — اشترك من صفحة الاشتراك",
    "message_en": "The computer edition needs the computer Merchant subscription.",
}
PERSONAL_UNAVAILABLE = {
    "code": "desktop_personal_unavailable",
    "message": "القسم الشخصي غير موجود في نسخة الكمبيوتر",
    "message_en": "The Personal section is not available on the computer.",
}
EMPLOYEE_NEEDS_PLAN = {
    "code": "desktop_plan_required",
    "message": "هذا الموظف يستخدم جهاز كمبيوتر — اشترك في باقة الكمبيوتر أولاً لتتمكن من دعوته",
    "message_en": "This employee uses a computer — subscribe to the computer plan first to invite them.",
}
WORKSPACE_NEEDS_PLAN = {
    "code": "desktop_plan_required",
    "message": "التاجر غير مشترك في باقة الكمبيوتر — لا يمكن العمل في متجره من الكمبيوتر حتى يشترك هو أو تشترك أنت",
    "message_en": "The merchant has no computer plan — subscribe, or ask the merchant to, to work from a computer.",
}
DEVICE_NOT_VERIFIED = {
    "code": "phone_verification_required",
    "message": "وثّق هذا الكمبيوتر برمز يصل إلى رقمك قبل الدخول",
    "message_en": "Verify this computer with a code sent to your number first.",
    "desktop": True,
}


async def device_verified(db, user_id, device_id: Optional[str]) -> bool:
    if not device_id:
        return False
    from sqlalchemy import select
    from ..entities.auth2_entities import AuthDevice

    dev = (await db.execute(select(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.device_id == device_id))).scalar_one_or_none()
    if dev is None or dev.revoked_at is not None:
        return False
    if getattr(dev, "desktop_verified_at", None) is not None:
        return True
    # The store review account signs in without codes (owner 11-12); its
    # computers follow the same rule.
    from ..entities.auth_entities import User
    from .auth2_service import store_review_account
    return store_review_account(await db.get(User, user_id))


async def mark_device_verified(db, user_id, device_id: Optional[str]) -> None:
    if not device_id:
        return
    from sqlalchemy import select
    from ..entities.auth2_entities import AuthDevice

    dev = (await db.execute(select(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.device_id == device_id))).scalar_one_or_none()
    if dev is not None and getattr(dev, "desktop_verified_at", None) is None:
        dev.desktop_verified_at = datetime.now(timezone.utc)


async def member_of_any(db, user_id) -> bool:
    from sqlalchemy import select
    from ..entities.branch_entities import BranchMember

    return (await db.execute(select(BranchMember.id).where(
        BranchMember.user_id == user_id, BranchMember.status == "active").limit(1))).first() is not None
