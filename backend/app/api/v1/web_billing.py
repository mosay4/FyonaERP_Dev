"""Web subscription checkout for erp.fyonacompany.com/pay (owner, 05-12).

iPhone users outside the storefronts where Apple allows an external link can
still subscribe on the company website (App Store guideline 3.1.3(b)); the
app itself never links here. The site talks only to this router, through a
same-origin proxy on the website's own nginx.

Flow: phone -> verification code (main device first, then WhatsApp; SMS last,
exactly like a new-device login) -> a short-lived *billing* token (type
``web_billing``: it is not an access token, so no other API accepts it, no
session and no device slot are created) -> Stripe Checkout through the same
``PaymentService.create_checkout_session`` the app uses (hosted redirect, or
Stripe Embedded Checkout inside the site page -- same session, same webhook).
Activation stays with the existing Stripe webhook. Nothing about the user is stored by the site.
"""
from __future__ import annotations

import re
import time
from typing import Optional
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, Header, HTTPException, Query, Request
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.database import get_db
from app.core.logging import get_logger
from app.core.rate_limiter import RateLimiter
from app.domain.entities.auth_entities import Organization, User
from app.domain.entities.payment_entities import StripePayment
from app.domain.services import auth2_service as a2
from app.domain.services.auth2_service import AuthError
from app.domain.services.otp import engine
from app.domain.services.otp.engine import OtpError
from app.domain.services.otp.secrets_box import decrypt_json, phone_hash
from app.domain.services.payment_service import PaymentService, StripeNotConfiguredError

router = APIRouter(prefix="/web-billing", tags=["Web billing"])
logger = get_logger("web_billing")

TOKEN_KIND = "web_billing"
TOKEN_TTL = 30 * 60
PAYLOAD_KIND = "web_billing"
PAID_KEYS = ("personal", "business", "premium")
CURRENCIES = ("usd", "sar", "aed", "yer")
_DEVICE_ID = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
WEB_DEVICE = {"name": "موقع FYONA — صفحة الاشتراك", "model": "Web", "os": "Browser",
              "os_version": ""}

_ip_limiter = RateLimiter(requests=20, window_seconds=3600, key_prefix="rl_webbill_ip")
_phone_limiter = RateLimiter(requests=6, window_seconds=3600, key_prefix="rl_webbill_ph")
_checkout_limiter = RateLimiter(requests=12, window_seconds=3600, key_prefix="rl_webbill_co")

_plans_cache: dict[str, tuple[float, dict]] = {}
_PLANS_TTL = 300.0


class StartIn(BaseModel):
    phone: str = Field(..., min_length=6, max_length=32)
    browser_id: str = Field(..., min_length=8, max_length=64)
    channel: Optional[str] = None
    locale: Optional[str] = None


class ChallengeIn(BaseModel):
    challenge_id: str


class ResendIn(BaseModel):
    challenge_id: str
    channel: Optional[str] = None


class VerifyIn(BaseModel):
    challenge_id: str
    code: str = Field(..., min_length=4, max_length=8)


class CheckoutIn(BaseModel):
    plan_id: UUID
    currency: str = "usd"
    # "embedded": Stripe's card form inside the site page (client_secret);
    # "hosted": the classic redirect to checkout.stripe.com (default, and the
    # site's automatic fallback when the embedded form cannot load).
    ui: Optional[str] = "hosted"


def _publishable_key() -> Optional[str]:
    """The browser-safe Stripe key, only when it really is a publishable key
    of the same mode as the server (never the secret key)."""
    key = (settings.STRIPE_PUBLISHABLE_KEY or "").strip()
    mode = (settings.STRIPE_MODE or "test").lower()
    return key if key.startswith(f"pk_{mode}_") else None


def _fail(err: Exception):
    if isinstance(err, (AuthError, OtpError)):
        raise HTTPException(status_code=err.status, detail=err.detail())
    raise err


def _ip(request: Request) -> Optional[str]:
    fwd = request.headers.get("X-Forwarded-For")
    if fwd:
        return fwd.split(",")[0].strip()[:64] or None
    return request.client.host[:64] if request.client else None


def _hint(phone_e164: Optional[str]) -> Optional[str]:
    from app.api.v1.auth2 import phone_hint
    return phone_hint(phone_e164)


def _view(view: dict) -> dict:
    return {k: view.get(k) for k in ("challenge_id", "channel", "status", "resend_after",
                                     "expires_in", "can_request_sms")}


async def _started(db: AsyncSession, ch, user: User) -> dict:
    view = await engine.status_view(db, ch)
    await db.commit()
    engine.kick(ch.id)
    out = _view(view)
    if out.get("channel") in ("whatsapp", "sms"):
        out["phone_hint"] = _hint(user.phone_e164)
    return out


async def _web_challenge(db: AsyncSession, challenge_id: str):
    ch = await engine.get(db, challenge_id)
    if ch is None or ch.purpose != "new_device":
        raise OtpError("otp_not_found", 404)
    payload = decrypt_json(ch.payload_enc) or {}
    if payload.get("kind") != PAYLOAD_KIND:
        raise OtpError("otp_not_found", 404)
    return ch, payload


async def _billing_user(db: AsyncSession, authorization: Optional[str]) -> User:
    raw = (authorization or "").removeprefix("Bearer ").strip()
    try:
        tok = a2.read_token(TOKEN_KIND, raw)
        user = await db.get(User, UUID(tok["sub"]))
    except (AuthError, KeyError, ValueError):
        raise HTTPException(status_code=401, detail={"code": "session_expired"})
    if user is None or user.status != "active":
        raise HTTPException(status_code=401, detail={"code": "session_expired"})
    return user


def _plan_key(plan: dict) -> Optional[str]:
    key = (plan.get("package_type") or "").strip().lower()
    if key in PAID_KEYS:
        return key
    names = f"{plan.get('name_en') or ''} {plan.get('name') or ''}".lower()
    if ("personal" in names and "business" in names) or "+" in names:
        return "premium"
    if "business" in names or "أعمال" in names:
        return "business"
    if "personal" in names or "شخص" in names:
        return "personal"
    return None


def _org_view(org: Optional[Organization]) -> dict:
    if org is None:
        return {"plan": None, "status": None, "ends_at": None}
    end = getattr(org, "subscription_end_date", None)
    return {"plan": getattr(org, "subscription_plan", None),
            "status": getattr(org, "subscription_status", None),
            "ends_at": end.isoformat() if end else None}


# ── Public ──
@router.get("/plans")
async def plans(currency: str = Query("usd"), db: AsyncSession = Depends(get_db)):
    cur = (currency or "usd").lower()
    if cur not in CURRENCIES:
        cur = "usd"
    hit = _plans_cache.get(cur)
    if hit and time.monotonic() - hit[0] < _PLANS_TTL:
        return hit[1]
    service = PaymentService(db)
    rows = await service.list_plans(target_currency=cur)
    out = []
    for p in rows:
        key = _plan_key(p)
        price = p.get("quote_amount_yearly") or p.get("price_yearly") or 0
        if key is None or not price or float(price) <= 0:
            continue
        out.append({"id": p["id"], "key": key, "name": p.get("name"), "name_en": p.get("name_en"),
                    "amount": round(float(price), 2),
                    "currency": (p.get("quote_currency") or p.get("currency") or cur).upper(),
                    "period": "yearly"})
    order = {k: i for i, k in enumerate(PAID_KEYS)}
    out.sort(key=lambda x: order.get(x["key"], 9))
    result = {"plans": out, "enabled": bool(await service._enabled())}
    _plans_cache[cur] = (time.monotonic(), result)
    return result


@router.post("/start")
async def start(body: StartIn, request: Request, db: AsyncSession = Depends(get_db)):
    ip = _ip(request) or "?"
    await _ip_limiter.check(ip)
    if not _DEVICE_ID.match(body.browser_id):
        raise HTTPException(status_code=422, detail={"code": "invalid_request"})
    try:
        info = a2.normalize(body.phone)
        await _phone_limiter.check(phone_hash(info.e164))
        user = await a2.user_by_phone(db, info.e164)
        if user is None or user.status != "active":
            raise AuthError("no_account", 404)
        web_id = f"web-{body.browser_id}"
        trusted = [d for d in await a2.trusted_devices(db, user.id) if d.device_id != web_id]
        prim = next((d for d in trusted if d.is_primary), None)
        options = (["device"] if trusted else []) + ["whatsapp"]
        channel = body.channel if body.channel in options else options[0]
        ch = await engine.start(
            db, purpose="new_device", phone_e164=user.phone_e164, channel=channel,
            locale=body.locale or user.preferred_language or "ar", user_id=user.id, ip=ip,
            device_id=web_id, idempotency_key=f"wb:{uuid4().hex}",
            payload={"kind": PAYLOAD_KIND, "user_id": str(user.id)},
            context={"device": dict(WEB_DEVICE)}, country=user.phone_country)
        out = await _started(db, ch, user)
        out["options"] = options
        out["primary_device"] = ({"name": prim.custom_name or prim.name, "model": prim.model}
                                 if prim else None)
        return out
    except (AuthError, OtpError) as err:
        _fail(err)


@router.post("/resend")
async def resend(body: ResendIn, db: AsyncSession = Depends(get_db)):
    try:
        ch, payload = await _web_challenge(db, body.challenge_id)
        ch = await engine.get(db, body.challenge_id, lock=True)
        user = await db.get(User, UUID(payload["user_id"]))
        if user is None:
            raise OtpError("otp_not_found", 404)
        has_trusted = any(d.device_id != ch.device_id
                          for d in await a2.trusted_devices(db, user.id))
        ch = await engine.resend(db, ch, body.channel, has_trusted_device=has_trusted)
        return await _started(db, ch, user)
    except (AuthError, OtpError) as err:
        _fail(err)


@router.post("/status")
async def challenge_status(body: ChallengeIn, db: AsyncSession = Depends(get_db)):
    try:
        ch, _ = await _web_challenge(db, body.challenge_id)
        return _view(await engine.status_view(db, ch))
    except (AuthError, OtpError) as err:
        _fail(err)


@router.post("/verify")
async def verify(body: VerifyIn, db: AsyncSession = Depends(get_db)):
    try:
        await _web_challenge(db, body.challenge_id)
        _ch, payload, _phone = await engine.verify(db, body.challenge_id, body.code.strip(),
                                                   purposes={"new_device"})
        user = await db.get(User, UUID(payload["user_id"]))
        if user is None or user.status != "active":
            raise AuthError("account_inactive", 403)
        await db.commit()
        org = await db.get(Organization, user.organization_id) if user.organization_id else None
        token = a2.make_token(TOKEN_KIND, {"sub": str(user.id)}, TOKEN_TTL)
        logger.info("web_billing_signed_in", user_id=str(user.id))
        return {"token": token, "expires_in": TOKEN_TTL,
                "name": (user.full_name or "").split(" ")[0] if getattr(user, "full_name", None) else None,
                "subscription": _org_view(org)}
    except (AuthError, OtpError) as err:
        _fail(err)


# ── Signed in (billing token) ──
@router.get("/me")
async def me(authorization: Optional[str] = Header(None), db: AsyncSession = Depends(get_db)):
    user = await _billing_user(db, authorization)
    org = await db.get(Organization, user.organization_id) if user.organization_id else None
    return {"name": (user.full_name or "").split(" ")[0] if getattr(user, "full_name", None) else None,
            "subscription": _org_view(org)}


@router.post("/checkout")
async def checkout(body: CheckoutIn, authorization: Optional[str] = Header(None),
                   db: AsyncSession = Depends(get_db)):
    user = await _billing_user(db, authorization)
    await _checkout_limiter.check(str(user.id))
    org = await db.get(Organization, user.organization_id) if user.organization_id else None
    if org is None:
        raise HTTPException(status_code=409, detail={"code": "no_organization"})
    cur = (body.currency or "usd").lower()
    if cur not in CURRENCIES:
        cur = "usd"
    base = settings.WEB_BILLING_URL.rstrip("/")
    publishable = _publishable_key()
    embedded = (body.ui or "").lower() == "embedded" and publishable is not None
    service = PaymentService(db)
    try:
        result = await service.create_checkout_session(
            user, org, body.plan_id, "yearly", cur, f"web_{user.id}_{body.plan_id}_{uuid4().hex[:12]}",
            success_url=f"{base}/done?session_id={{CHECKOUT_SESSION_ID}}",
            cancel_url=f"{base}?cancelled=1",
            ui_mode="embedded" if embedded else "hosted",
            return_url=f"{base}/done?session_id={{CHECKOUT_SESSION_ID}}" if embedded else None)
    except StripeNotConfiguredError:
        raise HTTPException(status_code=503, detail={"code": "payments_unavailable"})
    except ValueError as exc:
        raise HTTPException(status_code=400, detail={"code": "checkout_refused", "message": str(exc)})
    out = {"ui_mode": "embedded" if embedded else "hosted",
           "checkout_url": None if embedded else result["checkout_url"],
           "session_id": result.get("session_id"),
           "amount": result.get("display_amount"),
           "currency": result.get("display_currency"), "plan_name": result.get("plan_name")}
    if embedded:
        if not result.get("client_secret"):
            raise HTTPException(status_code=502, detail={"code": "payments_unavailable"})
        out["client_secret"] = result["client_secret"]
        out["publishable_key"] = publishable
    return out


@router.get("/payment")
async def payment_status(session_id: str = Query(..., min_length=8, max_length=255),
                         authorization: Optional[str] = Header(None),
                         db: AsyncSession = Depends(get_db)):
    user = await _billing_user(db, authorization)
    row = (await db.execute(select(StripePayment).where(
        StripePayment.stripe_checkout_session_id == session_id,
        StripePayment.user_id == user.id))).scalar_one_or_none()
    if row is None:
        raise HTTPException(status_code=404, detail={"code": "payment_not_found"})
    if row.status == "pending":
        try:
            await PaymentService(db).confirm_checkout_session(row)
        except Exception as exc:  # noqa: BLE001 - the webhook still activates
            logger.warning("web_billing_confirm_failed", error=str(exc))
    org = await db.get(Organization, user.organization_id) if user.organization_id else None
    return {"status": row.status, "plan_name": row.plan_name,
            "amount": row.amount, "currency": row.currency, "subscription": _org_view(org)}
