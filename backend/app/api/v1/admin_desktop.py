"""Administration of the computer (Windows) edition — «إدارة نسخة الكمبيوتر».

* GET/PUT ``/admin/desktop``: the Merchant plan (names, price, currency,
  period, features), selling on/off and the separate computer trial.
* GET ``/admin/desktop/subscribers``: accounts holding the computer plan or
  trial, with their computers.
* POST ``/admin/desktop/orgs/{org_id}/grant|cancel``: open/extend or stop
  the computer plan by hand.
* Bank-transfer requests for the computer plan appear in the usual requests
  list (plan «desktop») and are approved by ``approve_desktop_request``.
"""
from __future__ import annotations

import uuid
from datetime import datetime, timezone
from typing import Optional
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from ...api.deps import get_current_user_uuid, require_admin_perm
from ...api.responses import ok
from ...core.database import get_db
from ...core.logging import get_logger
from ...domain.entities.auth_entities import Organization, User
from ...domain.entities.auth2_entities import AuthDevice
from ...domain.entities.notification_entities import AppNotification
from ...domain.services import desktop_edition as desk
from ...domain.services.admin_settings_service import AdminSettingsService

logger = get_logger(__name__)
router = APIRouter(tags=["Admin - Desktop edition"])


class DesktopGrant(BaseModel):
    days: int = Field(ge=1, le=3650)


async def _overview(db: AsyncSession) -> dict:
    controls = await AdminSettingsService(db).get_controls()
    cfg = desk.merged(controls.get("desktop"))
    return {"config": cfg, "plan": desk.public_plan(cfg)}


@router.get("/admin/desktop")
async def get_desktop_admin(db: AsyncSession = Depends(get_db),
                            _=Depends(require_admin_perm("admin_controls", "read"))):
    out = await _overview(db)
    subs = await _subscribers(db, out["config"])
    out["counts"] = {
        "paid": sum(1 for s in subs if s["plan"] == desk.PLAN_KEY),
        "trial": sum(1 for s in subs if s["plan"] == "trial"),
        "expired": sum(1 for s in subs if not s["active"]),
        "computers": sum(s["computers"] for s in subs),
    }
    from sqlalchemy import func
    from ...domain.entities.admin_entities import SubscriptionRequest
    out["counts"]["pending_requests"] = (await db.execute(select(func.count(SubscriptionRequest.id)).where(
        SubscriptionRequest.plan_name == desk.PLAN_KEY, SubscriptionRequest.status == "pending"))).scalar() or 0
    return ok(out)


@router.put("/admin/desktop")
async def update_desktop_admin(body: dict, db: AsyncSession = Depends(get_db),
                               _=Depends(require_admin_perm("admin_controls", "update"))):
    try:
        update = desk.clean_update(body)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    svc = AdminSettingsService(db)
    controls = await svc.get_controls()
    controls["desktop"] = desk.apply(controls.get("desktop"), update)
    await svc.save_controls(controls)
    logger.info("desktop_config_updated", keys=sorted(update))
    return ok(await _overview(db), "تم حفظ إعدادات نسخة الكمبيوتر")


async def _subscribers(db: AsyncSession, cfg: dict) -> list[dict]:
    rows = (await db.execute(select(Organization).where(
        Organization.section_subscriptions.isnot(None)))).scalars().all()
    out = []
    now = datetime.now(timezone.utc)
    for org in rows:
        entries = org.section_subscriptions if isinstance(org.section_subscriptions, dict) else {}
        if not any(k in entries for k in desk.DESKTOP_KEYS):
            continue
        state = desk.access(org, cfg, now)
        owner = (await db.execute(select(User).where(User.organization_id == org.id, User.role == "owner")
                                  .order_by(User.created_at.asc()))).scalars().first()
        computers = 0
        if owner is not None:
            oss = (await db.execute(select(AuthDevice.os).where(
                AuthDevice.user_id == owner.id, AuthDevice.revoked_at.is_(None)))).scalars().all()
            computers = sum(1 for o in oss if desk.is_desktop_os(o))
        last = entries.get(desk.PLAN_KEY) or entries.get(desk.TRIAL_KEY) or {}
        out.append({
            "org_id": str(org.id), "name": org.name,
            "owner_name": owner.full_name if owner else None,
            "phone": owner.phone_e164 if owner else None,
            "active": state["active"], "plan": state["plan"],
            "end_date": state["end_date"] or last.get("end_date"),
            "status": last.get("status"), "computers": computers,
        })
    out.sort(key=lambda s: (not s["active"], s["end_date"] or ""), reverse=False)
    return out


@router.get("/admin/desktop/subscribers")
async def desktop_subscribers(db: AsyncSession = Depends(get_db),
                              _=Depends(require_admin_perm("admin_users", "read"))):
    cfg = (await _overview(db))["config"]
    return ok({"subscribers": await _subscribers(db, cfg)})


async def _notify(db: AsyncSession, org: Organization, title: str, body: str) -> None:
    users = (await db.execute(select(User).where(User.organization_id == org.id,
                                                 User.status == "active"))).scalars().all()
    for user in users:
        db.add(AppNotification(organization_id=org.id, user_id=user.id, type="success",
                               title=title, message=body, action="open_screen",
                               action_payload="/subscription"))
    await db.commit()
    try:
        from ...domain.services import push_service
        for user in users:
            await push_service.notify_user(db, user_id=user.id, title=title, body=body,
                                           action="open_screen", action_payload="/subscription")
    except Exception:  # noqa: BLE001 - best effort push
        pass


@router.post("/admin/desktop/orgs/{org_id}/grant")
async def desktop_grant(org_id: UUID, body: DesktopGrant, db: AsyncSession = Depends(get_db),
                        _=Depends(require_admin_perm("subscription_requests", "update"))):
    org = await db.get(Organization, org_id)
    if org is None:
        raise HTTPException(404, detail="الحساب غير موجود")
    start, end = desk.activate(org, body.days)
    await db.commit()
    cfg = (await _overview(db))["config"]
    await _notify(db, org, f"تم تفعيل {cfg['name_ar']}",
                  f"نسخة الكمبيوتر مفعلة حتى {end.date().isoformat()}")
    logger.info("desktop_granted", org_id=str(org_id), days=body.days)
    return ok({"start_date": start.isoformat(), "end_date": end.isoformat()})


@router.post("/admin/desktop/orgs/{org_id}/cancel")
async def desktop_cancel(org_id: UUID, db: AsyncSession = Depends(get_db),
                         _=Depends(require_admin_perm("subscription_requests", "update"))):
    org = await db.get(Organization, org_id)
    if org is None:
        raise HTTPException(404, detail="الحساب غير موجود")
    desk.cancel(org)
    await db.commit()
    logger.info("desktop_cancelled", org_id=str(org_id))
    return ok({"cancelled": True})


async def approve_desktop_request(db: AsyncSession, req, body, admin_id: UUID):
    """Approve a bank-transfer request for the computer plan (same checks as
    the phone plans: an active platform bank, a positive amount, a currency
    the bank accepts) — then a revenue row, a paid invoice and the period."""
    from ...domain.entities.admin_entities import PlatformBankAccount, SubscriptionRevenue
    from ...domain.entities.subscription_invoice_entities import SubscriptionInvoice
    from .admin import _bank_accepted_currencies, _org_for_request
    from .subscription_invoices import _generate_invoice_number

    cfg = desk.merged((await AdminSettingsService(db).get_controls()).get("desktop"))
    try:
        bank = await db.get(PlatformBankAccount, uuid.UUID(str(body.bank_account_id or "")))
    except (ValueError, TypeError):
        bank = None
    if bank is None:
        raise HTTPException(status_code=400, detail="يجب اختيار الحساب البنكي للمنصة قبل قبول الطلب")
    if bank.is_active is False:
        raise HTTPException(status_code=400, detail="الحساب البنكي غير فعال")
    amount = body.amount if body.amount is not None else (float(req.amount) if req.amount is not None else None)
    if amount is None or float(amount) <= 0:
        raise HTTPException(status_code=400, detail="يجب إدخال المبلغ المدفوع قبل الاعتماد")
    amount = float(amount)
    currency = (body.currency or req.currency or bank.currency or cfg["currency"]).upper()
    accepted = {c.upper() for c in _bank_accepted_currencies(bank)}
    if currency not in accepted:
        raise HTTPException(status_code=400,
                            detail=f"عملة {currency} غير مدعومة في بنك {bank.bank_name} — العملات المتاحة: {', '.join(sorted(accepted))}")
    try:
        org = await _org_for_request(db, req)
        renew_from = (desk.paid_entry(org) or {}).get("end_date")
        start, end = desk.activate(org, int(cfg["duration_days"]))
        if (await db.execute(select(SubscriptionRevenue).where(
                SubscriptionRevenue.request_id == req.id))).scalar_one_or_none() is None:
            db.add(SubscriptionRevenue(request_id=req.id, organization_id=req.organization_id,
                                       user_id=req.user_id, bank_account_id=bank.id,
                                       plan_name=desk.PLAN_KEY, period="yearly", amount=amount,
                                       currency=currency, note=f"إيراد اشتراك — {cfg['name_ar']} (كمبيوتر)"))
        req.status = "approved"
        req.reviewed_at = datetime.now(timezone.utc)
        req.reviewed_by = admin_id
        db.add(SubscriptionInvoice(
            invoice_number=await _generate_invoice_number(db), organization_id=req.organization_id,
            user_id=req.user_id, request_id=req.id, plan_name=desk.PLAN_KEY,
            plan_description=cfg["name_ar"], period="yearly", amount=amount, currency=currency,
            status="paid", payment_method="bank_transfer", bank_name=bank.bank_name,
            subscription_start_date=desk._aware(renew_from) or start, subscription_end_date=end,
            notes="تجديد اشتراك الكمبيوتر" if renew_from else "اشتراك نسخة الكمبيوتر"))
        await db.commit()
    except HTTPException:
        await db.rollback()
        raise
    except Exception:
        await db.rollback()
        logger.exception("approve_desktop_failed", req_id=str(req.id))
        raise HTTPException(status_code=500, detail="تعذر اعتماد الطلب — لم يتم حفظ أي تغيير")
    await _notify(db, org, f"تم تفعيل {cfg['name_ar']} ✅",
                  f"نسخة الكمبيوتر مفعلة حتى {end.date().isoformat()} — وثّق الكمبيوتر برمز ثم ادخل")
    logger.info("desktop_request_approved", req_id=str(req.id), amount=amount, currency=currency)
    return ok({"status": "approved", "plan_applied": True, "revenue_recorded": True,
               "edition": "desktop", "end_date": end.isoformat()})
