"""Apple In-App Purchase (StoreKit 2) — server-side verification and activation.

Trust model (nothing from the device is believed on its own):
- Every transaction / notification is an Apple JWS. Its x5c chain must end at
  the pinned Apple Root CA - G3, each certificate must be issued by the next,
  carry Apple's marker OIDs, and the JWS signature must verify with the leaf.
- bundleId must be ours; in Production the appAppleId must be ours too.
- The app sets appAccountToken = the FYONA user id at purchase. A transaction
  carrying another user's token is refused. The original transaction id is
  bound to the first FYONA account that presented it: restore on a different
  account is refused (one Apple subscription never unlocks two accounts).
- Idempotent per transaction id; notifications at most once per UUID.
- Periods are Apple's own purchase/expires dates (never extended twice).
- Same subscription group for the three products (configured in App Store
  Connect) lets Apple handle upgrade/downgrade, so a user never pays twice.

Stripe stays untouched; this module only adds the Apple provider.
"""
from __future__ import annotations

import base64
import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional
from uuid import UUID

import jwt
import structlog
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.domain.entities.apple_iap_entities import AppleIapNotification, AppleIapTransaction
from app.domain.entities.auth_entities import Organization, User
from app.domain.services import section_entitlements as ent

logger = structlog.get_logger()

BUNDLE_ID = os.getenv("APPLE_IAP_BUNDLE_ID", "com.fyona.erp.fyonaFlutter")
APP_APPLE_ID = int(os.getenv("APPLE_IAP_APP_ID", "6839845206"))
PRODUCTS = {
    "fyona.personal.yearly": "personal",
    "fyona.business.yearly": "business",
    "fyona.super.yearly": "premium",
}
PLAN_PRODUCTS = {plan: pid for pid, plan in PRODUCTS.items()}
ROOT_G3_SHA256 = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179"
_ROOT_PEM = Path(__file__).resolve().parents[2] / "core" / "apple_root_ca_g3.pem"
OID_LEAF = x509.ObjectIdentifier("1.2.840.113635.100.6.11.1")
OID_INTERMEDIATE = x509.ObjectIdentifier("1.2.840.113635.100.6.2.1")


class AppleIapError(Exception):
    def __init__(self, code: str, status: int = 400):
        super().__init__(code)
        self.code = code
        self.status = status


def enabled() -> bool:
    """The Apple button is offered only when the operator switched it on."""
    return os.getenv("APPLE_IAP_ENABLED", "false").strip().lower() in ("1", "true", "yes")


def allowed_environments() -> set[str]:
    raw = os.getenv("APPLE_IAP_ENVIRONMENTS", "Production,Sandbox")
    return {x.strip() for x in raw.split(",") if x.strip()}


def _root_cert() -> x509.Certificate:
    cert = x509.load_pem_x509_certificate(_ROOT_PEM.read_bytes())
    if cert.fingerprint(hashes.SHA256()).hex() != ROOT_G3_SHA256:
        raise AppleIapError("apple_root_mismatch", 500)
    return cert


def _b64url(data: str) -> bytes:
    return base64.urlsafe_b64decode(data + "=" * (-len(data) % 4))


def verify_jws(token: str, *, now: Optional[datetime] = None, root: Optional[x509.Certificate] = None) -> dict:
    """Verify an Apple-signed JWS and return its payload. Raises AppleIapError."""
    if not isinstance(token, str) or token.count(".") != 2:
        raise AppleIapError("malformed_jws")
    try:
        header = json.loads(_b64url(token.split(".")[0]))
    except Exception:  # noqa: BLE001
        raise AppleIapError("malformed_jws")
    if header.get("alg") != "ES256":
        raise AppleIapError("bad_alg")
    chain = header.get("x5c") or []
    if len(chain) != 3:
        raise AppleIapError("bad_chain")
    try:
        leaf, inter, top = (x509.load_der_x509_certificate(base64.b64decode(c)) for c in chain)
    except Exception:  # noqa: BLE001
        raise AppleIapError("bad_chain")
    root = root or _root_cert()
    if top.public_bytes(serialization.Encoding.DER) != root.public_bytes(serialization.Encoding.DER):
        raise AppleIapError("untrusted_root")
    now = now or datetime.now(timezone.utc)
    try:
        inter.verify_directly_issued_by(root)
        leaf.verify_directly_issued_by(inter)
    except Exception:  # noqa: BLE001
        raise AppleIapError("bad_chain")
    for cert in (leaf, inter):
        if not (cert.not_valid_before_utc <= now <= cert.not_valid_after_utc):
            raise AppleIapError("cert_expired")
    try:
        leaf.extensions.get_extension_for_oid(OID_LEAF)
        inter.extensions.get_extension_for_oid(OID_INTERMEDIATE)
    except x509.ExtensionNotFound:
        raise AppleIapError("not_apple_cert")
    try:
        return jwt.decode(token, key=leaf.public_key(), algorithms=["ES256"],
                          options={"verify_aud": False, "verify_exp": False})
    except jwt.PyJWTError:
        raise AppleIapError("bad_signature")


def _ms(value) -> Optional[datetime]:
    if value in (None, ""):
        return None
    return datetime.fromtimestamp(int(value) / 1000, tz=timezone.utc)


def check_app(payload: dict) -> str:
    """bundle / app id / environment of a decoded transaction or notification."""
    if payload.get("bundleId") != BUNDLE_ID:
        raise AppleIapError("wrong_bundle", 403)
    env = payload.get("environment") or ""
    if env not in allowed_environments():
        raise AppleIapError("environment_not_allowed", 403)
    if env == "Production" and payload.get("appAppleId") not in (None, APP_APPLE_ID):
        raise AppleIapError("wrong_app", 403)
    return env


def account_token(user_id) -> str:
    """appAccountToken the app passes at purchase: the FYONA user id (a UUID)."""
    return str(UUID(str(user_id)))


class AppleIapService:
    def __init__(self, db: AsyncSession):
        self.db = db

    async def _row(self, transaction_id: str) -> Optional[AppleIapTransaction]:
        return (await self.db.execute(select(AppleIapTransaction).where(
            AppleIapTransaction.transaction_id == transaction_id))).scalar_one_or_none()

    async def _owner_of(self, original_id: str) -> Optional[AppleIapTransaction]:
        return (await self.db.execute(select(AppleIapTransaction).where(
            AppleIapTransaction.original_transaction_id == original_id,
            AppleIapTransaction.user_id.is_not(None),
        ).order_by(AppleIapTransaction.created_at).limit(1))).scalars().first()

    async def submit(self, user: User, org: Organization, signed_transaction: str, *, source: str = "app",
                     now: Optional[datetime] = None) -> dict:
        """Purchase or restore from the app (StoreKit 2 jwsRepresentation)."""
        now = now or datetime.now(timezone.utc)
        tx = verify_jws(signed_transaction, now=now)
        env = check_app(tx)
        token = tx.get("appAccountToken")
        if token and token.lower() != account_token(user.id):
            raise AppleIapError("purchase_belongs_to_another_account", 409)
        return await self._apply(tx, env, user_id=user.id, org_id=org.id, source=source, now=now)

    async def _apply(self, tx: dict, env: str, *, user_id, org_id, source: str, now: datetime) -> dict:
        product = tx.get("productId")
        plan = PRODUCTS.get(product or "")
        if plan is None or tx.get("type") != "Auto-Renewable Subscription":
            raise AppleIapError("unknown_product", 400)
        tid = str(tx.get("transactionId") or "")
        oid = str(tx.get("originalTransactionId") or tid)
        if not tid:
            raise AppleIapError("malformed_transaction")
        owner = await self._owner_of(oid)
        if owner is not None and owner.user_id is not None and user_id is not None and owner.user_id != user_id:
            raise AppleIapError("purchase_belongs_to_another_account", 409)
        if user_id is None and owner is not None:
            user_id, org_id = owner.user_id, owner.organization_id
        if org_id is None:
            raise AppleIapError("unknown_account", 404)

        start, end = _ms(tx.get("purchaseDate")), _ms(tx.get("expiresDate"))
        revoked = tx.get("revocationDate") is not None
        upgraded = bool(tx.get("isUpgraded"))

        # Lock the organization: concurrent submits (app + notification) serialise here.
        org = (await self.db.execute(select(Organization).where(Organization.id == org_id)
                                     .with_for_update())).scalar_one_or_none()
        if org is None:
            raise AppleIapError("unknown_account", 404)
        row = await self._row(tid)
        if row is None:
            row = AppleIapTransaction(
                transaction_id=tid, original_transaction_id=oid, user_id=user_id,
                organization_id=org.id, product_id=product, plan=plan, environment=env,
                purchase_date=start, expires_date=end, price_milli=tx.get("price"),
                currency=tx.get("currency"), storefront=tx.get("storefront"), source=source,
                status="active",
            )
            self.db.add(row)
            await self.db.flush()
            fresh = True
        else:
            fresh = False

        activated = False
        if revoked:
            if row.status != "revoked":
                row.status = "revoked"
                current = ent.active_subscriptions(org, now).get(plan)
                if current and end and ent.aware(current.get("end_date")) == end:
                    ent.cancel(org, plan)
        elif upgraded:
            row.status = "upgraded"
        elif end is None or end <= now:
            row.status = "expired"
        elif fresh or row.status not in ("active",) or not self._covers(org, plan, end, now):
            try:
                ent.activate(org, plan, start=start or now, end=end, now=now)
                row.status = "active"
                activated = True
            except ValueError:
                # e.g. Premium already active from another provider: never
                # stack; Apple's own group handles upgrades. Ops can refund.
                row.status = "conflict"
        await self.db.commit()

        if activated:
            await self._after_activation(row, org, now)
        return self._status(row, org, now)

    @staticmethod
    def _covers(org, plan, end, now) -> bool:
        current = ent.active_subscriptions(org, now).get(plan)
        return bool(current) and ent.aware(current.get("end_date")) == end

    def _status(self, row: AppleIapTransaction, org, now) -> dict:
        snap = ent.active_subscriptions(org, now)
        return {
            "transaction_id": row.transaction_id,
            "plan": row.plan,
            "status": row.status,
            "expires_at": row.expires_date.isoformat() if row.expires_date else None,
            "environment": row.environment,
            "active_plans": sorted(snap.keys()),
            "invoice_number": row.invoice_number,
        }

    async def _after_activation(self, row: AppleIapTransaction, org, now) -> None:
        """Invoice, user write-through and the welcome notice — best effort."""
        try:
            row.invoice_number = await self._invoice(row, org, now)
            await self.db.commit()
        except Exception as exc:  # noqa: BLE001
            logger.warning("apple_invoice_failed", error=str(exc), tx=row.transaction_id)
        try:
            user = (await self.db.execute(select(User).where(User.id == row.user_id))).scalar_one_or_none()
            if user is not None:
                user.subscription_plan = org.subscription_plan
                user.subscription_status = "active"
                user.subscription_start_date = org.subscription_start_date
                user.subscription_end_date = org.subscription_end_date
                await self.db.commit()
        except Exception as exc:  # noqa: BLE001
            logger.warning("apple_user_sync_failed", error=str(exc))
        try:
            from app.domain.services.subscription_welcome import send_subscription_welcome
            await send_subscription_welcome(self.db, user_id=row.user_id, org_id=org.id,
                                            event=f"apple:{row.transaction_id}",
                                            invoice_no=row.invoice_number)
        except Exception as exc:  # noqa: BLE001
            logger.warning("apple_welcome_failed", error=str(exc))
        logger.info("apple_subscription_activated", org_id=str(org.id), plan=row.plan,
                    env=row.environment, tx=row.transaction_id)

    async def _invoice(self, row: AppleIapTransaction, org, now) -> Optional[str]:
        from sqlalchemy import func
        from app.domain.entities.subscription_invoice_entities import SubscriptionInvoice
        pid = f"apple:{row.transaction_id}"
        dup = (await self.db.execute(select(SubscriptionInvoice).where(
            SubscriptionInvoice.provider_payment_id == pid))).scalar_one_or_none()
        if dup is not None:
            return dup.invoice_number
        prefix = f"INV-{now.strftime('%Y%m%d')}"
        number = None
        for i in range(1, 50):
            cand = f"{prefix}-{i:04d}"
            used = (await self.db.execute(select(func.count()).select_from(SubscriptionInvoice)
                                          .where(SubscriptionInvoice.invoice_number == cand))).scalar() or 0
            if not used:
                number = cand
                break
        if number is None:
            number = f"{prefix}-A{row.transaction_id[-6:]}"
        plan_ar = {"personal": "شخصي", "business": "أعمال", "premium": "أعمال + شخصي"}.get(row.plan, row.plan)
        self.db.add(SubscriptionInvoice(
            invoice_number=number, organization_id=org.id, user_id=row.user_id,
            plan_name=row.plan, period="yearly",
            amount=(row.price_milli or 0) / 1000.0, currency=(row.currency or "USD").upper(),
            status="paid", payment_method="apple", provider_payment_id=pid,
            subscription_start_date=row.purchase_date or now,
            subscription_end_date=row.expires_date,
            notes=f"اشتراك عبر App Store — {plan_ar}",
        ))
        await self.db.flush()
        return number

    async def notification(self, signed_payload: str, *, now: Optional[datetime] = None) -> dict:
        """App Store Server Notifications V2 (renewal, refund, revoke, expiry…)."""
        now = now or datetime.now(timezone.utc)
        note = verify_jws(signed_payload, now=now)
        nid = str(note.get("notificationUUID") or "")
        ntype = str(note.get("notificationType") or "")
        data = note.get("data") or {}
        if not nid or not ntype:
            raise AppleIapError("malformed_notification")
        check_app({"bundleId": data.get("bundleId"), "environment": data.get("environment"),
                   "appAppleId": data.get("appAppleId")})
        if (await self.db.get(AppleIapNotification, nid)) is not None:
            return {"duplicate": True}
        result: dict = {"type": ntype}
        signed_tx = data.get("signedTransactionInfo")
        if signed_tx and ntype != "TEST":
            tx = verify_jws(signed_tx, now=now)
            env = check_app(tx)
            try:
                result = await self._apply(tx, env, user_id=None, org_id=None,
                                           source="notification", now=now)
            except AppleIapError as exc:
                # A purchase never seen in the app (no FYONA account bound
                # yet): kept as unknown; the app's own submit binds it later.
                if exc.code != "unknown_account":
                    raise
                result = {"type": ntype, "unbound": True}
            signed_renewal = data.get("signedRenewalInfo")
            if signed_renewal:
                info = verify_jws(signed_renewal, now=now)
                row = await self._row(str(tx.get("transactionId")))
                if row is not None and "autoRenewStatus" in info:
                    row.auto_renew = bool(info.get("autoRenewStatus"))
        self.db.add(AppleIapNotification(notification_uuid=nid, notification_type=ntype,
                                         subtype=note.get("subtype"),
                                         environment=data.get("environment")))
        await self.db.commit()
        return result

    async def summary(self, user: User, org: Organization) -> dict:
        rows = (await self.db.execute(select(AppleIapTransaction).where(
            AppleIapTransaction.organization_id == org.id).order_by(
            AppleIapTransaction.created_at.desc()).limit(5))).scalars().all()
        return {"transactions": [self._status(r, org, datetime.now(timezone.utc)) for r in rows]}


def config_snapshot() -> dict:
    """What the app needs; no secret ever leaves the server."""
    return {
        "enabled": enabled(),
        "products": [{"product_id": pid, "plan": plan, "period": "yearly"} for pid, plan in PRODUCTS.items()],
        # StoreKit storefronts (ISO alpha-3) where Apple lets the iOS app also
        # link out to the web checkout (Stripe in the external browser).
        "external_purchase_storefronts": [
            s.strip().upper() for s in os.getenv("APPLE_EXTERNAL_PURCHASE_STOREFRONTS", "USA").split(",") if s.strip()
        ],
    }

