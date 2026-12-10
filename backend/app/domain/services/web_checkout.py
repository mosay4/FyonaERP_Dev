"""Company-site payments beyond the plain Checkout session (owner, 07-12).

* Live plan prices for the site (no Stripe round-trip, never cached).
* A PaymentIntent for Stripe Elements: the three card fields live in
  Stripe's own iframes inside the FYONA page; card data never reaches FYONA.
* A plan paid for a number that has no account yet: it waits on the number
  and opens with the account that later PROVES that number.

Everything is charged from the plan's current admin price (``_resolve_charge``)
and activated by the SAME handlers as the Stripe webhook, so one payment
activates once whichever of the webhook and the site's own confirmation
arrives first.
"""
from __future__ import annotations

import json
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from typing import Optional
from uuid import uuid4

from sqlalchemy import select

from app.core.config import settings
from app.core.logging import get_logger
from app.domain.entities.auth_entities import Organization, User
from app.domain.entities.payment_entities import Plan, StripePayment, WebPrepaidSubscription
from app.domain.services.payment_service import PaymentService, StripeNotConfiguredError  # noqa: F401
from app.domain.services.section_entitlements import PAID_PLANS, validate_purchase

logger = get_logger("web_checkout")

WEB_KEY_PREFIX = "webpi_"
REUSE_WINDOW = timedelta(hours=12)
# An intent in one of these states can still take a card.
_OPEN = ("requires_payment_method", "requires_confirmation", "requires_action")


class AlreadyPrepaid(ValueError):
    """This number already holds the same paid plan, waiting for its account."""


def _now() -> datetime:
    return datetime.now(timezone.utc)


class WebCheckout(PaymentService):
    # ── Prices ──
    async def web_plans(self, currency: str) -> list[dict]:
        """Active paid plans at the price a payment made now would charge."""
        await self.ensure_plans_seeded()
        rows = (await self.db.execute(
            select(Plan).where(Plan.is_active.is_(True)).order_by(Plan.name.asc()))).scalars().all()
        out = []
        for plan in rows:
            key = self._plan_package_key(plan)
            if key not in PAID_PLANS:
                continue
            try:
                quote = await self._quote_plan(plan, "yearly", currency)
            except (ValueError, StripeNotConfiguredError):
                continue
            amount = float(quote.get("amount") or 0)
            if amount <= 0:
                continue
            out.append({"id": str(plan.id), "key": key, "name": plan.name,
                        "name_en": plan.name_en, "amount": round(amount, 2),
                        "currency": (quote.get("currency") or currency).upper(),
                        "period": "yearly"})
        return out

    # ── PaymentIntent for the card fields ──
    def _intent_out(self, *, intent, amount_minor: int, currency: str, plan: Plan, ref: str) -> dict:
        minor = self.STRIPE_CURRENCY_MINOR_UNITS.get(currency.lower(), 100)
        return {"status": "ready", "client_secret": intent.client_secret,
                "saves_card": bool(getattr(intent, "setup_future_usage", None)),
                "payment_intent": intent.id, "ref": ref,
                "amount": float(amount_minor) / minor, "currency": currency.upper(),
                "plan_name": plan.name}

    def _create_intent(self, stripe, *, amount_minor: int, currency: str, plan: Plan,
                       metadata: dict, key: str, customer_id: Optional[str] = None):
        # An account's card is kept by Stripe on the account's own customer
        # (owner 07-12: saved automatically), exactly like a card paid in the
        # app. Saving never charges: renewal stays the account's own choice.
        extra = {"customer": customer_id, "setup_future_usage": "off_session"} if customer_id else {}
        try:
            return stripe.PaymentIntent.create(
                amount=int(amount_minor), currency=currency, **extra,
                # Card only: the page shows number, expiry and CVC and nothing
                # else. 3-D Secure is Stripe's own step when the bank asks.
                payment_method_types=["card"],
                description=f"FYONA — {plan.name_en or plan.name or 'Subscription'} (Yearly)",
                metadata=metadata, idempotency_key=key)
        except Exception as exc:  # noqa: BLE001
            low = str(exc).lower()
            if "minimum" in low or "at least" in low or "amount_too_small" in low:
                raise ValueError("المبلغ أقل من الحد الأدنى للدفع الإلكتروني.") from exc
            raise

    async def intent_for_user(self, user: User, org: Organization, plan_id, currency: str) -> dict:
        if not await self._enabled():
            raise StripeNotConfiguredError("Stripe غير مفعّل")
        plan = await self.get_plan(plan_id)
        if not plan or not plan.is_active:
            raise ValueError("الباقة غير موجودة")
        validate_purchase(org, self._plan_package_key(plan))
        stripe = await self._stripe()
        charge = await self._resolve_charge(plan, "yearly", currency)
        amount_minor, cur = int(charge["amount_minor"]), charge["currency"]

        # One open payment per (account, plan, price): going back and forth
        # or reloading the page never opens a second one.
        rows = (await self.db.execute(
            select(StripePayment).where(
                StripePayment.user_id == user.id, StripePayment.plan_id == plan.id,
                StripePayment.status == "pending", StripePayment.amount_minor == amount_minor,
                StripePayment.currency == cur.upper(),
                StripePayment.idempotency_key.like(f"{WEB_KEY_PREFIX}%"),
                StripePayment.stripe_payment_intent_id.isnot(None),
                StripePayment.created_at > _now() - REUSE_WINDOW,
            ).order_by(StripePayment.created_at.desc()).limit(1))).scalars().all()
        for row in rows:
            try:
                intent = stripe.PaymentIntent.retrieve(row.stripe_payment_intent_id)
            except Exception as exc:  # noqa: BLE001
                logger.warning("web_intent_retrieve_failed", error=str(exc))
                break
            state = getattr(intent, "status", "")
            if state == "succeeded":
                await self._on_payment_intent_succeeded(intent)
                return {"status": "paid", "payment_intent": intent.id, "ref": str(row.id)}
            if state == "processing":
                return {"status": "processing", "payment_intent": intent.id, "ref": str(row.id)}
            if state in _OPEN:
                return self._intent_out(intent=intent, amount_minor=amount_minor, currency=cur,
                                        plan=plan, ref=str(row.id))
            row.status = "canceled"

        customer_id = None
        try:
            customer_id = await self.get_or_create_customer(user, org)
        except Exception as exc:  # noqa: BLE001 - the payment itself must not fail on this
            logger.warning("web_intent_customer_failed", error=str(exc))
        minor = self.STRIPE_CURRENCY_MINOR_UNITS.get(cur, 100)
        key = f"{WEB_KEY_PREFIX}{uuid4().hex}"
        payment = StripePayment(
            user_id=user.id, organization_id=org.id, provider="stripe", plan_id=plan.id,
            plan_name=plan.name, period="yearly", amount=float(amount_minor) / minor,
            amount_minor=amount_minor, currency=cur.upper(), status="pending",
            mode=settings.STRIPE_MODE or "test", base_amount=charge["base_amount"],
            base_currency=(charge.get("base_currency") or "USD").upper(),
            exchange_rate=charge["exchange_rate"],
            fx_source=charge.get("fx_source") or charge["source"], idempotency_key=key,
            metadata_=json.dumps({"period": "yearly", "channel": "web"}))
        self.db.add(payment)
        await self.db.flush()
        intent = self._create_intent(stripe, amount_minor=amount_minor, currency=cur, plan=plan, key=key,
                                     customer_id=customer_id, metadata={
            "fyona_user_id": str(user.id), "fyona_org_id": str(org.id),
            "fyona_plan_id": str(plan.id), "fyona_plan_name": plan.name or "",
            "fyona_payment_id": str(payment.id), "fyona_period": "yearly",
            "fyona_amount_minor": amount_minor, "fyona_currency": cur,
            "fyona_display_currency": charge.get("display_currency") or "",
            "fyona_display_amount": charge.get("display_amount") or "",
            "fyona_idempotency_key": key, "fyona_channel": "web"})
        payment.stripe_payment_intent_id = intent.id
        await self.db.commit()
        logger.info("web_intent_created", user_id=str(user.id), plan_id=str(plan.id),
                    intent_id=intent.id, amount_minor=amount_minor, currency=cur)
        return self._intent_out(intent=intent, amount_minor=amount_minor, currency=cur,
                                plan=plan, ref=str(payment.id))

    async def settle_payment(self, payment: StripePayment) -> str:
        """The site's own confirmation of a card-field payment still marked
        pending: ask Stripe, and only when Stripe reports it succeeded run the
        SAME handler as the ``payment_intent.succeeded`` webhook."""
        if payment.status != "pending" or not payment.stripe_payment_intent_id:
            return payment.status
        stripe = await self._stripe()
        try:
            intent = stripe.PaymentIntent.retrieve(payment.stripe_payment_intent_id)
        except Exception as exc:  # noqa: BLE001
            logger.warning("web_intent_retrieve_failed", error=str(exc))
            return payment.status
        if getattr(intent, "status", None) == "succeeded":
            await self._on_payment_intent_succeeded(intent)
            await self.db.refresh(payment)
        return payment.status

    # ── Automatic renewal asked for on the site ──
    @staticmethod
    def _meta(payment: StripePayment) -> dict:
        try:
            data = json.loads(payment.metadata_ or "{}")
            return data if isinstance(data, dict) else {}
        except Exception:  # noqa: BLE001
            return {}

    async def set_auto_renew_consent(self, payment: StripePayment, consent: bool) -> None:
        """The payer's own answer on the sheet shown after the payment is
        paid (the switch is on; they may turn it off before «موافق»).
        Recording charges and schedules nothing."""
        def answer(meta: dict) -> None:
            meta["auto_renew_answered"] = True
            if consent:
                meta["auto_renew_consent"] = True
                meta["auto_renew_consent_at"] = _now().isoformat()
            else:
                meta.pop("auto_renew_consent", None)
                meta.pop("auto_renew_consent_at", None)

        await self._change_meta(payment.id, answer)

    async def _change_meta(self, payment_id, change) -> None:
        """One writer at a time for a payment's stored answers (10-12: «موافق»
        pressed twice at once — the second press wrote back the notes it had
        read before the first one bound the renewal, so the page showed
        «pending» until the two-minute takeover bound it a second time).
        The row is locked and read again; only the caller's keys change."""
        row = (await self.db.execute(
            select(StripePayment).where(StripePayment.id == payment_id)
            .with_for_update().execution_options(populate_existing=True))).scalar_one()
        meta = self._meta(row)
        change(meta)
        row.metadata_ = json.dumps(meta)
        await self.db.commit()

    async def apply_auto_renew(self, payment: StripePayment) -> Optional[str]:
        """After a PAID site payment whose payer agreed: bind the card that
        just paid to the account's renewal (same path as the app's invoice
        button). First charge is at the end of the paid period, never now.
        Returns "on" | "pending" | "failed" | None (not asked). Safe to call
        repeatedly and from several workers at once."""
        meta = self._meta(payment)
        if payment.status != "paid" or not meta.get("auto_renew_consent"):
            return None
        if meta.get("auto_renew") == "on":
            return "on"
        tries = int(meta.get("auto_renew_tries") or 0)
        if tries >= 3:
            return "failed"
        user = await self.db.get(User, payment.user_id) if payment.user_id else None
        org = await self.db.get(Organization, payment.organization_id) if payment.organization_id else None
        if user is None or org is None:
            return "failed"
        payment_id, intent_id = payment.id, payment.stripe_payment_intent_id
        # One caller at a time (page polls and the webhook arrive together):
        # a renewal must never be created twice for one payment.
        won = await self._begin_activation(f"autorenew:{payment_id}")
        await self.db.commit()
        if not won:
            return "pending"
        payment = await self.db.get(StripePayment, payment_id)
        await self.db.refresh(payment)
        if self._meta(payment).get("auto_renew") == "on":
            return "on"
        state = "failed"
        try:
            result = await self.activate_auto_renew_after_payment(user, org, payment_intent_id=intent_id)
            state = "on" if result.get("activated") else "failed"
        except Exception as exc:  # noqa: BLE001 - the plan itself is already active
            logger.warning("web_auto_renew_failed", payment_id=str(payment_id), error=str(exc))
            try:
                await self.db.rollback()
            except Exception:  # noqa: BLE001
                pass
        def result(meta: dict) -> None:
            meta["auto_renew"] = state
            meta["auto_renew_tries"] = tries + 1

        await self._change_meta(payment_id, result)
        logger.info("web_auto_renew_applied", payment_id=str(payment_id), state=state)
        return state

    async def apply_auto_renew_for_intent(self, intent_id) -> None:
        """Webhook side: the browser may be closed when the bank answers."""
        if not intent_id:
            return
        payment = await self._payment_by_intent(str(intent_id))
        if payment is not None:
            await self.apply_auto_renew(payment)

    async def invoice_for_payment(self, payment: StripePayment) -> Optional[dict]:
        """The invoice of a paid site payment, as the app shows it."""
        from app.domain.entities.subscription_invoice_entities import SubscriptionInvoice
        if payment.status != "paid" or not payment.stripe_payment_intent_id:
            return None
        inv = (await self.db.execute(
            select(SubscriptionInvoice).where(
                SubscriptionInvoice.organization_id == payment.organization_id,
                SubscriptionInvoice.provider_payment_id == payment.stripe_payment_intent_id,
            ).limit(1))).scalar_one_or_none()
        if inv is None:
            return None
        return {"number": inv.invoice_number, "plan": inv.plan_name, "period": inv.period or "yearly",
                "amount": float(inv.amount or 0), "currency": (inv.currency or "").upper(),
                "start": inv.subscription_start_date.isoformat() if inv.subscription_start_date else None,
                "end": inv.subscription_end_date.isoformat() if inv.subscription_end_date else None,
                "card_brand": inv.card_brand,
                "issued_at": inv.created_at.isoformat() if inv.created_at else None}

    @staticmethod
    def invoice_for_prepaid(row: WebPrepaidSubscription) -> Optional[dict]:
        """A plan paid for a number without an account: its year starts when
        the number registers in the app, so the receipt has no dates yet."""
        if row.status not in ("paid", "claimed"):
            return None
        return {"number": f"FW-{row.id.hex[:10].upper()}", "plan": row.plan_key or row.plan_name,
                "period": row.period or "yearly", "amount": float(row.amount or 0),
                "currency": (row.currency or "").upper(), "start": None, "end": None,
                "card_brand": None,
                "issued_at": row.created_at.isoformat() if row.created_at else None}

    # ── A plan for a number without an account ──
    async def prepaid_waiting(self, e164: Optional[str]) -> list[WebPrepaidSubscription]:
        if not e164:
            return []
        return list((await self.db.execute(
            select(WebPrepaidSubscription).where(
                WebPrepaidSubscription.phone_e164 == e164,
                WebPrepaidSubscription.status == "paid",
            ).order_by(WebPrepaidSubscription.paid_at.asc()))).scalars().all())

    async def _prepaid_charge(self, e164: str, plan_id, currency: str):
        if not await self._enabled():
            raise StripeNotConfiguredError("Stripe غير مفعّل")
        plan = await self.get_plan(plan_id)
        if not plan or not plan.is_active:
            raise ValueError("الباقة غير موجودة")
        key = self._plan_package_key(plan)
        if key not in PAID_PLANS:
            raise ValueError("الباقة غير موجودة")
        for row in await self.prepaid_waiting(e164):
            if row.plan_key in (key, "premium"):
                raise AlreadyPrepaid("already_prepaid")
        charge = await self._resolve_charge(plan, "yearly", currency)
        return plan, key, charge

    def _prepaid_row(self, e164: str, plan: Plan, key: str, charge: dict) -> WebPrepaidSubscription:
        amount_minor, cur = int(charge["amount_minor"]), charge["currency"]
        minor = self.STRIPE_CURRENCY_MINOR_UNITS.get(cur, 100)
        return WebPrepaidSubscription(
            phone_e164=e164, plan_id=plan.id, plan_name=plan.name, plan_key=key, period="yearly",
            amount=float(amount_minor) / minor, amount_minor=amount_minor, currency=cur.upper(),
            base_amount=charge["base_amount"],
            base_currency=(charge.get("base_currency") or "USD").upper(),
            exchange_rate=charge["exchange_rate"],
            fx_source=charge.get("fx_source") or charge["source"],
            mode=settings.STRIPE_MODE or "test", status="pending")

    @staticmethod
    def _prepaid_meta(row: WebPrepaidSubscription, plan: Plan) -> dict:
        return {"fyona_prepaid_id": str(row.id), "fyona_plan_id": str(plan.id),
                "fyona_plan_name": plan.name or "", "fyona_period": "yearly",
                "fyona_amount_minor": row.amount_minor, "fyona_currency": row.currency.lower(),
                "fyona_channel": "web_prepaid"}

    async def intent_for_phone(self, e164: str, plan_id, currency: str) -> dict:
        plan, key, charge = await self._prepaid_charge(e164, plan_id, currency)
        stripe = await self._stripe()
        amount_minor, cur = int(charge["amount_minor"]), charge["currency"]
        rows = (await self.db.execute(
            select(WebPrepaidSubscription).where(
                WebPrepaidSubscription.phone_e164 == e164,
                WebPrepaidSubscription.plan_id == plan.id,
                WebPrepaidSubscription.status == "pending",
                WebPrepaidSubscription.amount_minor == amount_minor,
                WebPrepaidSubscription.currency == cur.upper(),
                WebPrepaidSubscription.stripe_payment_intent_id.isnot(None),
                WebPrepaidSubscription.created_at > _now() - REUSE_WINDOW,
            ).order_by(WebPrepaidSubscription.created_at.desc()).limit(1))).scalars().all()
        for row in rows:
            try:
                intent = stripe.PaymentIntent.retrieve(row.stripe_payment_intent_id)
            except Exception as exc:  # noqa: BLE001
                logger.warning("web_intent_retrieve_failed", error=str(exc))
                break
            state = getattr(intent, "status", "")
            if state == "succeeded":
                await self.on_prepaid_paid(intent)
                return {"status": "paid", "payment_intent": intent.id, "ref": str(row.id)}
            if state == "processing":
                return {"status": "processing", "payment_intent": intent.id, "ref": str(row.id)}
            if state in _OPEN:
                return self._intent_out(intent=intent, amount_minor=amount_minor, currency=cur,
                                        plan=plan, ref=str(row.id))
            row.status = "failed"
        row = self._prepaid_row(e164, plan, key, charge)
        self.db.add(row)
        await self.db.flush()
        intent = self._create_intent(stripe, amount_minor=amount_minor, currency=cur, plan=plan,
                                     metadata=self._prepaid_meta(row, plan),
                                     key=f"{WEB_KEY_PREFIX}{uuid4().hex}")
        row.stripe_payment_intent_id = intent.id
        await self.db.commit()
        logger.info("web_prepaid_intent_created", prepaid_id=str(row.id), plan_id=str(plan.id),
                    intent_id=intent.id, amount_minor=amount_minor, currency=cur)
        return self._intent_out(intent=intent, amount_minor=amount_minor, currency=cur,
                                plan=plan, ref=str(row.id))

    async def checkout_for_phone(self, e164: str, plan_id, currency: str, *, ui_mode: str,
                                 success_url: str, cancel_url: str, return_url: Optional[str]) -> dict:
        """Stripe Checkout (hosted or embedded) for a number without an account."""
        plan, key, charge = await self._prepaid_charge(e164, plan_id, currency)
        stripe = await self._stripe()
        row = self._prepaid_row(e164, plan, key, charge)
        self.db.add(row)
        await self.db.flush()
        page = ({"ui_mode": "embedded", "return_url": return_url} if ui_mode == "embedded"
                else {"success_url": success_url, "cancel_url": cancel_url})
        meta = self._prepaid_meta(row, plan)
        session = stripe.checkout.Session.create(
            payment_method_types=["card"], mode="payment", locale="en",
            line_items=[{"quantity": 1, "price_data": {
                "currency": row.currency.lower(), "unit_amount": row.amount_minor,
                "product_data": {"name": f"FYONA — {plan.name or 'Subscription'} (Yearly)",
                                 "description": "FYONA ERP subscription plan"}}}],
            metadata=meta, payment_intent_data={"metadata": meta}, **page)
        row.stripe_checkout_session_id = session.id
        await self.db.commit()
        logger.info("web_prepaid_checkout_created", prepaid_id=str(row.id), session_id=session.id)
        return {"checkout_url": session.url, "session_id": session.id, "ui_mode": ui_mode,
                "client_secret": getattr(session, "client_secret", None) if ui_mode == "embedded" else None,
                "plan_name": plan.name, "display_amount": row.amount, "display_currency": row.currency}

    async def _prepaid_by_ref(self, *, intent_id=None, session_id=None, prepaid_id=None,
                              lock: bool = False) -> Optional[WebPrepaidSubscription]:
        q = select(WebPrepaidSubscription)
        if intent_id:
            q = q.where(WebPrepaidSubscription.stripe_payment_intent_id == str(intent_id))
        elif session_id:
            q = q.where(WebPrepaidSubscription.stripe_checkout_session_id == str(session_id))
        elif prepaid_id:
            try:
                from uuid import UUID
                q = q.where(WebPrepaidSubscription.id == UUID(str(prepaid_id)))
            except (TypeError, ValueError):
                return None
        else:
            return None
        if lock:
            q = q.with_for_update()
        return (await self.db.execute(q)).scalar_one_or_none()

    async def on_prepaid_paid(self, obj, event_id: Optional[str] = None) -> None:
        """A succeeded PaymentIntent or a completed Checkout session that
        carries ``fyona_prepaid_id``: keep the plan on the number."""
        meta = getattr(obj, "metadata", {}) or {}
        own_id = str(getattr(obj, "id", "") or "")
        row = await self._prepaid_by_ref(prepaid_id=meta.get("fyona_prepaid_id"), lock=True)
        if row is None:
            logger.warning("web_prepaid_unknown", object_id=own_id)
            return
        if row.status == "pending":
            if own_id.startswith("cs_") and getattr(obj, "payment_status", "paid") != "paid":
                logger.warning("web_prepaid_unpaid_session", session_id=own_id)
                return
            if not self._verify_intent_amount(obj, row.amount_minor, row.currency):
                logger.warning("web_prepaid_amount_mismatch", prepaid_id=str(row.id))
                row.status = "failed"
                await self.db.commit()
                return
            row.status = "paid"
            row.paid_at = _now()
            if own_id.startswith("cs_"):
                pi = getattr(obj, "payment_intent", None)
                if isinstance(pi, dict):
                    pi = pi.get("id")
                row.stripe_payment_intent_id = pi or row.stripe_payment_intent_id
            await self.db.commit()
            logger.info("web_prepaid_paid", prepaid_id=str(row.id), plan=row.plan_key)
        else:
            await self.db.commit()  # release the row lock
        # The account may have appeared (and proved the number) meanwhile.
        from app.domain.services import auth2_service as a2
        user = await a2.user_by_phone(self.db, row.phone_e164)
        if user is not None and user.status == "active" and not a2.verification_pending(user):
            await self.claim_prepaid(user)

    async def settle_prepaid(self, row: WebPrepaidSubscription) -> str:
        if row.status != "pending":
            return row.status
        stripe = await self._stripe()
        try:
            if row.stripe_payment_intent_id:
                obj = stripe.PaymentIntent.retrieve(row.stripe_payment_intent_id)
                done = getattr(obj, "status", None) == "succeeded"
            elif row.stripe_checkout_session_id:
                obj = stripe.checkout.Session.retrieve(row.stripe_checkout_session_id)
                done = (getattr(obj, "status", None) == "complete"
                        and getattr(obj, "payment_status", None) == "paid")
            else:
                return row.status
        except Exception as exc:  # noqa: BLE001
            logger.warning("web_prepaid_retrieve_failed", error=str(exc))
            return row.status
        if done:
            await self.on_prepaid_paid(obj)
            await self.db.refresh(row)
        return row.status

    async def on_prepaid_refunded(self, intent_id) -> None:
        row = await self._prepaid_by_ref(intent_id=intent_id, lock=True)
        if row is not None and row.status == "paid":
            row.status = "refunded"
        await self.db.commit()

    async def claim_prepaid(self, user: User) -> int:
        """Open the plans waiting on this account's PROVED number. Each row is
        taken under a row lock and activated through the same code as any
        Stripe payment (invoice, revenue, welcome notice), exactly once."""
        if user is None or not user.phone_e164 or not user.organization_id:
            return 0
        from app.domain.services import auth2_service as a2
        if user.status != "active" or a2.verification_pending(user):
            return 0
        ids = [r.id for r in await self.prepaid_waiting(user.phone_e164)]
        claimed = 0
        for rid in ids:
            row = await self._prepaid_by_ref(prepaid_id=rid, lock=True)
            if row is None or row.status != "paid" or not row.stripe_payment_intent_id:
                await self.db.commit()
                continue
            org = await self._get_organization(user.organization_id)
            try:
                validate_purchase(org, row.plan_key or row.plan_name)
            except ValueError:
                # The account already holds Premium: the payment stays on the
                # number (support decides), nothing is lost or doubled.
                logger.warning("web_prepaid_claim_refused", prepaid_id=str(row.id), user_id=str(user.id))
                await self.db.commit()
                continue
            payment = StripePayment(
                user_id=user.id, organization_id=org.id, provider="stripe", plan_id=row.plan_id,
                plan_name=row.plan_name, period=row.period or "yearly", amount=row.amount,
                amount_minor=row.amount_minor, currency=row.currency, status="paid",
                mode=row.mode, base_amount=row.base_amount, base_currency=row.base_currency,
                exchange_rate=row.exchange_rate, fx_source=row.fx_source,
                stripe_payment_intent_id=row.stripe_payment_intent_id,
                stripe_checkout_session_id=row.stripe_checkout_session_id,
                idempotency_key=f"webprepaid_{row.id}",
                metadata_=json.dumps({"period": row.period or "yearly", "channel": "web_prepaid"}))
            self.db.add(payment)
            row.status = "claimed"
            row.claimed_user_id = user.id
            row.claimed_at = _now()
            await self.db.flush()
            paid = SimpleNamespace(
                id=row.stripe_payment_intent_id, payment_intent=None, customer=None,
                subscription=None, amount=row.amount_minor, currency=(row.currency or "usd").lower(),
                metadata={"fyona_user_id": str(user.id), "fyona_org_id": str(org.id),
                          "fyona_plan_id": str(row.plan_id) if row.plan_id else "",
                          "fyona_plan_name": row.plan_name or row.plan_key or "",
                          "fyona_payment_id": str(payment.id),
                          "fyona_period": row.period or "yearly"})
            await self._activate_subscription(paid)
            claimed += 1
            logger.info("web_prepaid_claimed", prepaid_id=str(rid), user_id=str(user.id))
        return claimed


async def claim_for_user(db, user: Optional[User]) -> int:
    """Best-effort claim in its OWN database session (it commits): the
    caller's transaction is never touched and never broken by it."""
    if user is None or not user.phone_e164:
        return 0
    try:
        waiting = (await db.execute(
            select(WebPrepaidSubscription.id).where(
                WebPrepaidSubscription.phone_e164 == user.phone_e164,
                WebPrepaidSubscription.status == "paid").limit(1))).first()
        if waiting is None:
            return 0
        from app.core.database import async_session_factory
        async with async_session_factory() as session:
            fresh = await session.get(User, user.id)
            return await WebCheckout(session).claim_prepaid(fresh)
    except Exception as exc:  # noqa: BLE001
        logger.error("web_prepaid_claim_failed", user_id=str(user.id), error=str(exc))
        return 0


async def waiting_sections(db, e164: Optional[str]) -> set[str]:
    """Sections a plan waiting on this number would open."""
    if not e164:
        return set()
    keys = (await db.execute(
        select(WebPrepaidSubscription.plan_key).where(
            WebPrepaidSubscription.phone_e164 == e164,
            WebPrepaidSubscription.status == "paid"))).scalars().all()
    out: set[str] = set()
    for key in keys:
        out |= {"personal", "business"} if key == "premium" else {key}
    return out & {"personal", "business"}
