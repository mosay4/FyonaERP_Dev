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

Owner, 07-12: a number already PROVED inside the app is recognised at once
(no second code on the site; such a token never shows the account's name);
a number without an account can pay too -- the plan waits on the number
(``web_prepaid_subscriptions``) and opens with the account that later proves
it. Prices are read live on every request. With ``WEB_BILLING_ELEMENTS`` the
card is taken by Stripe Elements (number, expiry, CVC) on a PaymentIntent.
"""
from __future__ import annotations

import re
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
from app.domain.entities.payment_entities import WebPrepaidSubscription
from app.domain.services.payment_service import PaymentService, StripeNotConfiguredError
from app.domain.services.section_entitlements import active_subscriptions
from app.domain.services.web_checkout import AlreadyPrepaid, WebCheckout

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


class IntentIn(BaseModel):
    plan_id: UUID
    currency: str = "usd"


class AutoRenewIn(BaseModel):
    payment_intent: str = Field(..., min_length=8, max_length=255)
    consent: bool = False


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


class _Subject:
    """Who a billing token speaks for: an account (``otp``: a code was
    entered on the site; ``phone``: the number was already proved in the
    app) or a bare number without an account (``user`` is None)."""

    def __init__(self, user: Optional[User], phone: str, level: str):
        self.user, self.phone, self.level = user, phone, level

    @property
    def key(self) -> str:
        return str(self.user.id) if self.user is not None else f"ph:{phone_hash(self.phone)}"


async def _subject(db: AsyncSession, authorization: Optional[str]) -> _Subject:
    raw = (authorization or "").removeprefix("Bearer ").strip()
    expired = HTTPException(status_code=401, detail={"code": "session_expired"})
    try:
        tok = a2.read_token(TOKEN_KIND, raw)
    except AuthError:
        raise expired
    if tok.get("sub"):
        try:
            user = await db.get(User, UUID(str(tok["sub"])))
        except ValueError:
            raise expired
        if user is None or user.status != "active":
            raise expired
        return _Subject(user, user.phone_e164 or "", "otp" if tok.get("lvl") != "phone" else "phone")
    phone = str(tok.get("ph") or "")
    if not phone.startswith("+"):
        raise expired
    # The number got an account since: sign in again as that account.
    if await a2.user_by_phone(db, phone) is not None:
        raise expired
    return _Subject(None, phone, "phone")


async def _billing_user(db: AsyncSession, authorization: Optional[str]) -> User:
    subject = await _subject(db, authorization)
    if subject.user is None:
        raise HTTPException(status_code=401, detail={"code": "session_expired"})
    return subject.user


async def _state(db: AsyncSession, subject: _Subject) -> dict:
    """What the site shows: current plan(s) of the account, or the plan
    already waiting on a number without an account."""
    user = subject.user
    if user is None:
        waiting = await WebCheckout(db).prepaid_waiting(subject.phone)
        return {"account": "none", "name": None, "phone_hint": _hint(subject.phone),
                "subscription": _org_view(None), "active": [],
                "waiting": [{"key": w.plan_key} for w in waiting]}
    org = await db.get(Organization, user.organization_id) if user.organization_id else None
    active = []
    if org is not None:
        for key, value in active_subscriptions(org).items():
            if key in PAID_KEYS:
                active.append({"key": key, "ends_at": value.get("end_date")})
    name = None
    if subject.level == "otp" and getattr(user, "full_name", None):
        name = (user.full_name or "").split(" ")[0]
    return {"account": "user", "name": name, "phone_hint": _hint(user.phone_e164),
            "subscription": _org_view(org), "active": active, "waiting": []}


def _pay_ui() -> str:
    return "elements" if (settings.WEB_BILLING_ELEMENTS and _publishable_key()) else "checkout"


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
    """Read from the plans table on every request: a price changed in the
    admin app shows on the site at once (owner, 07-12). No Stripe call."""
    cur = (currency or "usd").lower()
    if cur not in CURRENCIES:
        cur = "usd"
    service = WebCheckout(db)
    order = {k: i for i, k in enumerate(PAID_KEYS)}
    out = sorted(await service.web_plans(cur), key=lambda x: order.get(x["key"], 9))
    return {"plans": out, "enabled": bool(await service._enabled()), "pay_ui": _pay_ui()}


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
        if user is not None and user.status != "active":
            raise AuthError("no_account", 404)
        if user is None:
            # No account yet: the plan is kept on the number and opens with
            # the account that later proves it (owner, 07-12).
            subject = _Subject(None, info.e164, "phone")
            token = a2.make_token(TOKEN_KIND, {"ph": info.e164}, TOKEN_TTL)
            logger.info("web_billing_number_without_account")
            return {"status": "signed_in", "token": token, "expires_in": TOKEN_TTL,
                    **await _state(db, subject)}
        if not a2.verification_pending(user):
            # Already proved inside the app: no second code on the site.
            subject = _Subject(user, info.e164, "phone")
            token = a2.make_token(TOKEN_KIND, {"sub": str(user.id), "lvl": "phone"}, TOKEN_TTL)
            logger.info("web_billing_recognised", user_id=str(user.id))
            return {"status": "signed_in", "token": token, "expires_in": TOKEN_TTL,
                    **await _state(db, subject)}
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
        token = a2.make_token(TOKEN_KIND, {"sub": str(user.id), "lvl": "otp"}, TOKEN_TTL)
        logger.info("web_billing_signed_in", user_id=str(user.id))
        return {"token": token, "expires_in": TOKEN_TTL,
                **await _state(db, _Subject(user, user.phone_e164 or "", "otp"))}
    except (AuthError, OtpError) as err:
        _fail(err)


# ── Signed in (billing token) ──
@router.get("/me")
async def me(authorization: Optional[str] = Header(None), db: AsyncSession = Depends(get_db)):
    return await _state(db, await _subject(db, authorization))


def _refused(exc: ValueError):
    if isinstance(exc, AlreadyPrepaid):
        raise HTTPException(status_code=409, detail={"code": "already_prepaid"})
    if "Premium already includes" in str(exc):
        raise HTTPException(status_code=409, detail={"code": "plan_included"})
    raise HTTPException(status_code=400, detail={"code": "checkout_refused", "message": str(exc)})


@router.post("/intent")
async def intent(body: IntentIn, authorization: Optional[str] = Header(None),
                 db: AsyncSession = Depends(get_db)):
    """A PaymentIntent for the card fields (Stripe Elements) of the site."""
    subject = await _subject(db, authorization)
    await _checkout_limiter.check(subject.key)
    publishable = _publishable_key()
    if _pay_ui() != "elements" or publishable is None:
        raise HTTPException(status_code=409, detail={"code": "elements_unavailable"})
    cur = (body.currency or "usd").lower()
    if cur not in CURRENCIES:
        cur = "usd"
    service = WebCheckout(db)
    try:
        if subject.user is None:
            out = await service.intent_for_phone(subject.phone, body.plan_id, cur)
        else:
            user = subject.user
            org = await db.get(Organization, user.organization_id) if user.organization_id else None
            if org is None:
                raise HTTPException(status_code=409, detail={"code": "no_organization"})
            out = await service.intent_for_user(user, org, body.plan_id, cur)
    except StripeNotConfiguredError:
        raise HTTPException(status_code=503, detail={"code": "payments_unavailable"})
    except ValueError as exc:
        _refused(exc)
    out["publishable_key"] = publishable
    return out


@router.post("/checkout")
async def checkout(body: CheckoutIn, authorization: Optional[str] = Header(None),
                   db: AsyncSession = Depends(get_db)):
    subject = await _subject(db, authorization)
    await _checkout_limiter.check(subject.key)
    cur = (body.currency or "usd").lower()
    if cur not in CURRENCIES:
        cur = "usd"
    base = settings.WEB_BILLING_URL.rstrip("/")
    publishable = _publishable_key()
    embedded = (body.ui or "").lower() == "embedded" and publishable is not None
    done = f"{base}/done?session_id={{CHECKOUT_SESSION_ID}}"
    try:
        if subject.user is None:
            result = await WebCheckout(db).checkout_for_phone(
                subject.phone, body.plan_id, cur, ui_mode="embedded" if embedded else "hosted",
                success_url=done, cancel_url=f"{base}?cancelled=1",
                return_url=done if embedded else None)
        else:
            user = subject.user
            org = await db.get(Organization, user.organization_id) if user.organization_id else None
            if org is None:
                raise HTTPException(status_code=409, detail={"code": "no_organization"})
            # The account's e-mail is shown by Stripe's form: only to someone
            # who entered a code on the site, and never a placeholder address.
            show_email = subject.level == "otp" and not a2.is_placeholder_email(user.email)
            result = await PaymentService(db).create_checkout_session(
                user, org, body.plan_id, "yearly", cur, f"web_{user.id}_{body.plan_id}_{uuid4().hex[:12]}",
                success_url=done, cancel_url=f"{base}?cancelled=1",
                ui_mode="embedded" if embedded else "hosted",
                return_url=done if embedded else None, show_email=show_email)
    except StripeNotConfiguredError:
        raise HTTPException(status_code=503, detail={"code": "payments_unavailable"})
    except ValueError as exc:
        _refused(exc)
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


@router.post("/auto-renew")
async def auto_renew(body: AutoRenewIn, authorization: Optional[str] = Header(None),
                     db: AsyncSession = Depends(get_db)):
    """The payer's answer to «renew automatically», asked after the payment
    is paid. With consent the card that paid is bound to the renewal now
    (first charge at the end of the paid period)."""
    subject = await _subject(db, authorization)
    await _checkout_limiter.check(subject.key)
    if subject.user is None:
        raise HTTPException(status_code=409, detail={"code": "account_required"})
    row = (await db.execute(
        select(StripePayment).where(
            StripePayment.user_id == subject.user.id,
            StripePayment.stripe_payment_intent_id == body.payment_intent))).scalar_one_or_none()
    if row is None or row.status not in ("pending", "paid"):
        raise HTTPException(status_code=404, detail={"code": "payment_not_found"})
    service = WebCheckout(db)
    row_id = row.id
    await service.set_auto_renew_consent(row, bool(body.consent))
    state = None
    if body.consent:
        row = await db.get(StripePayment, row_id)
        try:
            state = await service.apply_auto_renew(row)
        except Exception as exc:  # noqa: BLE001 - the plan is active either way
            logger.warning("web_auto_renew_failed", error=str(exc))
            state = "failed"
    return {"consent": bool(body.consent), "auto_renew": state}


@router.get("/payment")
async def payment_status(session_id: Optional[str] = Query(None, min_length=8, max_length=255),
                         payment_intent: Optional[str] = Query(None, min_length=8, max_length=255),
                         authorization: Optional[str] = Header(None),
                         db: AsyncSession = Depends(get_db)):
    """What became of one payment of the signed-in number. A payment still
    pending is confirmed with Stripe right here (same handlers as the
    webhook), so the plan opens at once even when the webhook is late."""
    subject = await _subject(db, authorization)
    if not session_id and not payment_intent:
        raise HTTPException(status_code=422, detail={"code": "invalid_request"})
    missing = HTTPException(status_code=404, detail={"code": "payment_not_found"})
    service = WebCheckout(db)
    if subject.user is None:
        q = select(WebPrepaidSubscription).where(WebPrepaidSubscription.phone_e164 == subject.phone)
        q = q.where(WebPrepaidSubscription.stripe_checkout_session_id == session_id if session_id
                    else WebPrepaidSubscription.stripe_payment_intent_id == payment_intent)
        row = (await db.execute(q)).scalar_one_or_none()
        if row is None:
            raise missing
        try:
            await service.settle_prepaid(row)
        except Exception as exc:  # noqa: BLE001 - the webhook still records it
            logger.warning("web_billing_confirm_failed", error=str(exc))
        state = "paid" if row.status in ("paid", "claimed") else row.status
        return {"status": state, "plan_name": row.plan_name, "amount": row.amount,
                "currency": row.currency, "prepaid": True,
                "invoice": service.invoice_for_prepaid(row), "auto_renew": None,
                **await _state(db, subject)}
    user = subject.user
    q = select(StripePayment).where(StripePayment.user_id == user.id)
    q = q.where(StripePayment.stripe_checkout_session_id == session_id if session_id
                else StripePayment.stripe_payment_intent_id == payment_intent)
    row = (await db.execute(q)).scalar_one_or_none()
    if row is None:
        raise missing
    if row.status == "pending":
        try:
            if row.stripe_checkout_session_id:
                await service.confirm_checkout_session(row)
            else:
                await service.settle_payment(row)
        except Exception as exc:  # noqa: BLE001 - the webhook still activates
            logger.warning("web_billing_confirm_failed", error=str(exc))
    renew = invoice = None
    ask = False
    if row.status == "paid":
        row_id = row.id
        try:
            renew = await service.apply_auto_renew(row)
        except Exception as exc:  # noqa: BLE001 - the plan is active either way
            logger.warning("web_auto_renew_failed", error=str(exc))
        row = await db.get(StripePayment, row_id)
        invoice = await service.invoice_for_payment(row)
        # Asked once, after the payment is really paid (owner 07-12).
        ask = not service._meta(row).get("auto_renew_answered")
    return {"status": row.status, "plan_name": row.plan_name, "amount": row.amount,
            "currency": row.currency, "prepaid": False, "invoice": invoice,
            "auto_renew": renew, "renew_ask": ask, **await _state(db, subject)}
