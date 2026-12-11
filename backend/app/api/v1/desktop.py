"""Computer edition: its own Merchant plan (owner, 11-12).

The status a computer reads is ``GET /subscription/status`` (projected by
``desktop_edition.project_status``). Here: start the computer trial and send
a bank-transfer request for the computer plan. Neither touches the phone
sections or the phone's «pending» gate.
"""
from __future__ import annotations

import asyncio
import os
import uuid as uuid_lib
from typing import List, Optional
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Request, UploadFile
from sqlalchemy import select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.deps import get_current_org_id, get_current_user_uuid
from app.api.responses import ok
from app.core.database import get_db
from app.core.logging import get_logger
from app.core.paths import UPLOAD_ROOT
from app.domain.entities.auth_entities import Organization, User
from app.domain.entities.notification_entities import AppNotification
from app.domain.services import desktop_card_frame as desk_card_frame
from app.domain.services import desktop_edition as desk

logger = get_logger(__name__)
router = APIRouter(prefix="/desktop", tags=["Desktop edition"])

_ALLOWED_EXT = {".png", ".jpg", ".jpeg", ".webp", ".heic", ".heif", ".avif"}
_MAX_PROOF = 5 * 1024 * 1024


def _require_computer(request: Request) -> None:
    if not desk.is_desktop_request(request):
        raise HTTPException(400, detail={"code": "desktop_only",
                                         "message": "هذه الباقة تُشترى من نسخة الكمبيوتر فقط"})


async def _own_org(db: AsyncSession, org_id: str, user_id: UUID) -> Organization:
    user = await db.get(User, user_id)
    org = await db.get(Organization, UUID(str(org_id)))
    if user is None or org is None or user.organization_id != org.id:
        raise HTTPException(403, detail="الاشتراك يخص حسابك فقط")
    return org


@router.get("/plan")
async def desktop_plan(db: AsyncSession = Depends(get_db)):
    """The computer plan as the administration priced it (public), with the
    admin's card switch (the same Stripe switch as the phones)."""
    from app.domain.services.payment_service import PaymentService
    try:
        stripe_on = await PaymentService(db)._enabled()
    except Exception:  # noqa: BLE001 - shown as «card unavailable»
        stripe_on = False
    from app.core.config import settings
    pk = settings.STRIPE_PUBLISHABLE_KEY if stripe_on else None
    # The publishable key is public by design (the in-app card fields need it).
    return ok({**desk.public_plan(await desk.load_config(db)), "stripe": bool(stripe_on and pk),
               "stripe_pk": pk or ""})


@router.post("/trial")
async def desktop_trial(request: Request,
                        user_id: UUID = Depends(get_current_user_uuid),
                        org_id: str = Depends(get_current_org_id),
                        db: AsyncSession = Depends(get_db)):
    _require_computer(request)
    org = await _own_org(db, org_id, user_id)
    cfg = await desk.load_config(db)
    try:
        start, end = desk.start_trial(org, cfg, device_id=request.headers.get("X-Device-Id"))
    except ValueError as exc:
        raise HTTPException(400, detail=str(exc))
    await db.commit()
    logger.info("desktop_trial_started", org_id=str(org.id), days=cfg["trial"]["days"])
    return ok({"start_date": start.isoformat(), "end_date": end.isoformat(),
               "days": cfg["trial"]["days"]}, "تم تفعيل تجربة نسخة الكمبيوتر")


@router.post("/subscribe")
async def desktop_subscribe(request: Request,
                            currency: str = Form(""),
                            proof_images: List[UploadFile] | None = File(None),
                            user_id: UUID = Depends(get_current_user_uuid),
                            org_id: str = Depends(get_current_org_id),
                            db: AsyncSession = Depends(get_db)):
    """Bank-transfer request for the computer plan; the administration
    approves it like any request (the price is the server's, never the app's)."""
    _require_computer(request)
    org = await _own_org(db, org_id, user_id)
    cfg = await desk.load_config(db)
    if not cfg.get("enabled", True):
        raise HTTPException(400, detail="بيع اشتراك الكمبيوتر متوقف حالياً من الإدارة")
    from app.domain.services import payment_methods_config as pmc
    from app.domain.services.admin_settings_service import AdminSettingsService
    if not pmc.bank_transfer_open((await AdminSettingsService(db).get_controls()).get("payment_methods")):
        raise HTTPException(400, detail="الدفع بالتحويل البنكي متوقف حالياً")
    if not proof_images:
        raise HTTPException(400, detail="أرفق صورة إشعار التحويل")
    pending = (await db.execute(text(
        "SELECT 1 FROM subscription_requests WHERE organization_id = :org AND status = 'pending' LIMIT 1"),
        {"org": str(org.id)})).first()
    if pending is not None:
        raise HTTPException(400, detail="لديك طلب اشتراك قيد المراجعة حالياً")

    paths: list[str] = []
    folder = os.path.join(UPLOAD_ROOT, "subscription_proofs")
    os.makedirs(folder, exist_ok=True)
    for upload in proof_images[:6]:
        ext = os.path.splitext(upload.filename or "")[1].lower()
        if ext not in _ALLOWED_EXT:
            raise HTTPException(400, detail=f"صيغة الملف غير مدعومة: {upload.filename or ''}")
        content = await upload.read()
        if not content:
            raise HTTPException(400, detail="الملف المرفق فارغ")
        if len(content) > _MAX_PROOF:
            raise HTTPException(400, detail="حجم الصورة يتجاوز الحد المسموح (5 ميجابايت)")
        name = f"{org.id}_{uuid_lib.uuid4().hex}{ext}"

        def _write(path=os.path.join(folder, name), data=content):
            with open(path, "wb") as fh:
                fh.write(data)
        await asyncio.to_thread(_write)
        paths.append(f"subscription_proofs/{name}")

    import json
    try:
        await db.execute(text("""
            INSERT INTO subscription_requests (id, user_id, organization_id, plan_id, plan_name, status,
                proof_image, proof_images, period, currency, amount, created_at)
            VALUES (gen_random_uuid(), :user_id, :org_id, :plan, :plan, 'pending', :proof, :proofs,
                    'yearly', :currency, :amount, NOW())
        """), {"user_id": str(user_id), "org_id": str(org.id), "plan": desk.PLAN_KEY,
               "proof": paths[0], "proofs": json.dumps(paths), "currency": cfg["currency"],
               "amount": cfg["price"] if cfg["price"] > 0 else None})
        await db.commit()
    except IntegrityError:
        await db.rollback()
        raise HTTPException(400, detail="لديك طلب اشتراك قيد المراجعة حالياً")

    title = "طلب اشتراك كمبيوتر جديد"
    body = f"وصل طلب «{cfg['name_ar']}» من {org.name or str(org.id)[:8]} — {cfg['price']:g} {cfg['currency']}"
    try:
        admins = (await db.execute(select(User).where(User.is_platform_admin.is_(True),
                                                      User.status == "active"))).scalars().all()
        for admin in admins:
            db.add(AppNotification(organization_id=admin.organization_id, user_id=admin.id,
                                   type="info", title=title, message=body, action="open_screen",
                                   action_payload="/admin/subscription-requests"))
        await db.commit()
        from app.domain.services import push_service
        await push_service.notify_platform_admins(db, title=title, body=body, action="open_screen",
                                                  action_payload="/admin/subscription-requests")
    except Exception as exc:  # noqa: BLE001 - never breaks the request itself
        logger.warning("desktop_request_admin_notify_failed", error=str(exc))
    logger.info("desktop_request_created", org_id=str(org.id), files=len(paths))
    return ok({"status": "pending"}, "تم إرسال طلب الاشتراك للمراجعة")


# ── Card payment (Stripe) + automatic renewal (owner 11-12) ──

@router.post("/stripe/checkout")
async def desktop_stripe_checkout(request: Request,
                                  user_id: UUID = Depends(get_current_user_uuid),
                                  org_id: str = Depends(get_current_org_id),
                                  db: AsyncSession = Depends(get_db)):
    """A Stripe page for the computer plan at the admin price; the card is
    saved for the yearly automatic renewal (same as the phones)."""
    _require_computer(request)
    org = await _own_org(db, org_id, user_id)
    cfg = await desk.load_config(db)
    if not cfg.get("enabled", True):
        raise HTTPException(400, detail="بيع اشتراك الكمبيوتر متوقف حالياً من الإدارة")
    from app.domain.services.desktop_stripe import DesktopStripe
    from app.domain.services.payment_service import StripeNotConfiguredError
    service = DesktopStripe(db)
    try:
        result = await service.create_checkout(await db.get(User, user_id), org, cfg)
    except StripeNotConfiguredError:
        raise HTTPException(400, detail="الدفع بالبطاقة متوقف حالياً")
    except ValueError as exc:
        raise HTTPException(400, detail=str(exc))
    except Exception as exc:  # noqa: BLE001 - Stripe unreachable / refused
        logger.warning("desktop_checkout_failed", org_id=str(org.id), error=str(exc))
        raise HTTPException(502, detail="تعذّر فتح صفحة الدفع الآن، حاول بعد قليل")
    return ok(result)


@router.post("/stripe/intent")
async def desktop_stripe_intent(request: Request,
                                user_id: UUID = Depends(get_current_user_uuid),
                                org_id: str = Depends(get_current_org_id),
                                db: AsyncSession = Depends(get_db)):
    """In-app card payment (owner 11-12, round 3: never out to a website):
    a PaymentIntent at the admin price the app confirms with Stripe's own
    card fields inside the app; the card is saved for the yearly renewal."""
    _require_computer(request)
    org = await _own_org(db, org_id, user_id)
    cfg = await desk.load_config(db)
    if not cfg.get("enabled", True):
        raise HTTPException(400, detail="بيع اشتراك الكمبيوتر متوقف حالياً من الإدارة")
    from app.domain.services.desktop_stripe import DesktopStripe
    from app.domain.services.payment_service import StripeNotConfiguredError
    try:
        result = await DesktopStripe(db).create_intent(await db.get(User, user_id), org, cfg)
    except StripeNotConfiguredError:
        raise HTTPException(400, detail="الدفع بالبطاقة متوقف حالياً")
    except ValueError as exc:
        raise HTTPException(400, detail=str(exc))
    except Exception as exc:  # noqa: BLE001 - Stripe unreachable / refused
        logger.warning("desktop_intent_failed", org_id=str(org.id), error=str(exc))
        raise HTTPException(502, detail="تعذّر بدء الدفع الآن، حاول بعد قليل")
    if not result.get("publishable_key"):
        raise HTTPException(400, detail="الدفع بالبطاقة متوقف حالياً")
    return ok(result)


@router.get("/stripe/card-frame", include_in_schema=False)
async def desktop_card_frame():
    """Stripe's secure card fields for the app's embedded view (no data,
    no secrets: the app hands the key and the payment to it in memory)."""
    from fastapi.responses import HTMLResponse
    return HTMLResponse(desk_card_frame.PAGE, headers={
        "Cache-Control": "no-store",
        "Content-Security-Policy": desk_card_frame.CSP,
        "X-Robots-Tag": "noindex",
    })


@router.get("/stripe/payments/{payment_id}")
async def desktop_stripe_payment(payment_id: str, request: Request,
                                 user_id: UUID = Depends(get_current_user_uuid),
                                 org_id: str = Depends(get_current_org_id),
                                 db: AsyncSession = Depends(get_db)):
    """The app watches its card payment; a paid one activates here when the
    webhook has not arrived yet (one activation either way)."""
    org = await _own_org(db, org_id, user_id)
    from app.domain.services.desktop_stripe import DesktopStripe
    try:
        return ok(await DesktopStripe(db).payment_status(payment_id, org))
    except LookupError as exc:
        raise HTTPException(404, detail=str(exc))


@router.get("/auto-renew")
async def desktop_auto_renew(user_id: UUID = Depends(get_current_user_uuid),
                             org_id: str = Depends(get_current_org_id),
                             db: AsyncSession = Depends(get_db)):
    org = await _own_org(db, org_id, user_id)
    from app.domain.services.desktop_stripe import DesktopStripe
    return ok({"enabled": bool(await DesktopStripe(db).auto_renew_state(org))})


@router.delete("/auto-renew")
async def desktop_auto_renew_stop(user_id: UUID = Depends(get_current_user_uuid),
                                  org_id: str = Depends(get_current_org_id),
                                  db: AsyncSession = Depends(get_db)):
    org = await _own_org(db, org_id, user_id)
    from app.domain.services.desktop_stripe import DesktopStripe
    await DesktopStripe(db).stop_auto_renew(org)
    return ok({"enabled": False}, "تم إيقاف التجديد التلقائي")
