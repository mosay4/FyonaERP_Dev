"""Apple In-App Purchase endpoints (StoreKit 2). Stripe routes are untouched.

  GET  /payments/apple/config         products, enabled flag, external-purchase storefronts
  POST /payments/apple/transactions   purchase / restore (signed transaction from the app)
  GET  /payments/apple/status         this account's latest Apple transactions
  POST /payments/apple/notifications  App Store Server Notifications V2 (Apple-signed)
"""
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.deps import get_current_user_uuid
from app.api.responses import ok
from app.core.database import get_db
from app.core.logging import get_logger
from app.domain.entities.auth_entities import Organization, User
from app.domain.services import apple_iap

router = APIRouter(tags=["Payments"])
logger = get_logger("apple_iap_api")


MESSAGES = {
    "purchase_belongs_to_another_account": (
        "هذا الاشتراك مرتبط بحساب فيونا آخر.",
        "This subscription belongs to another FYONA account."),
    "environment_not_allowed": ("بيئة الشراء غير مفعلة.", "This purchase environment is not enabled."),
    "unknown_product": ("الباقة غير معروفة.", "Unknown subscription product."),
}


def _refuse(exc: "apple_iap.AppleIapError") -> HTTPException:
    ar, en = MESSAGES.get(exc.code, ("تعذر التحقق من عملية الشراء.", "The purchase could not be verified."))
    return HTTPException(status_code=exc.status,
                         detail={"code": exc.code, "message_ar": ar, "message_en": en})


class AppleTransactionIn(BaseModel):
    signed_transaction: str = Field(..., min_length=20, max_length=20000)
    source: str = Field("app", pattern="^(app|restore)$")


async def _account(db: AsyncSession, user_id: UUID):
    user = (await db.execute(select(User).where(User.id == user_id))).scalar_one_or_none()
    if user is None or getattr(user, "is_deleted", False):
        raise HTTPException(status_code=401, detail="user_not_found")
    # The purchaser's OWN organization: an employee's purchase never lands on
    # the merchant they work for.
    org = (await db.execute(select(Organization).where(
        Organization.id == user.organization_id))).scalar_one_or_none()
    if org is None:
        raise HTTPException(status_code=404, detail="organization_not_found")
    return user, org


@router.get("/payments/apple/config")
async def apple_config():
    return ok(apple_iap.config_snapshot())


@router.post("/payments/apple/transactions")
async def apple_transaction(body: AppleTransactionIn,
                            user_id: UUID = Depends(get_current_user_uuid),
                            db: AsyncSession = Depends(get_db)):
    user, org = await _account(db, user_id)
    try:
        result = await apple_iap.AppleIapService(db).submit(user, org, body.signed_transaction,
                                                            source=body.source)
    except apple_iap.AppleIapError as exc:
        logger.warning("apple_transaction_refused", code=exc.code, user_id=str(user_id))
        raise _refuse(exc)
    return ok(result)


@router.get("/payments/apple/status")
async def apple_status(user_id: UUID = Depends(get_current_user_uuid),
                       db: AsyncSession = Depends(get_db)):
    user, org = await _account(db, user_id)
    return ok(await apple_iap.AppleIapService(db).summary(user, org))


@router.post("/payments/apple/notifications")
async def apple_notifications(request: Request, db: AsyncSession = Depends(get_db)):
    try:
        body = await request.json()
        signed = body.get("signedPayload") if isinstance(body, dict) else None
    except Exception:  # noqa: BLE001
        signed = None
    if not signed:
        return JSONResponse(status_code=400, content={"detail": "signedPayload required"})
    try:
        result = await apple_iap.AppleIapService(db).notification(signed)
    except apple_iap.AppleIapError as exc:
        logger.warning("apple_notification_refused", code=exc.code)
        # 4xx for forged/foreign payloads; Apple only retries on 5xx/timeouts.
        return JSONResponse(status_code=exc.status if exc.status < 500 else 500,
                            content={"detail": exc.code})
    logger.info("apple_notification", **{k: v for k, v in result.items() if k in ("type", "status", "plan")})
    return {"status": "received"}
