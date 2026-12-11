"""Auth v2 building blocks: phone accounts, trusted devices, sessions.

Sessions stay the round-14 ``user_sessions`` rows (3-device cap, sid in the
access token, refresh rotation); the session ``fingerprint`` is the device
id so one install always reuses its own slot, and the session primary flag
mirrors the device primary.
"""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
from typing import Optional
from uuid import UUID, uuid4

from app.core.jwt_compat import JWTError, jwt
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.logging import get_logger
from app.core.phone_validation import PhoneInfo, normalize_phone
from app.domain.entities.auth2_entities import AuthDevice, PrimaryTransfer
from app.domain.entities.auth_entities import Organization, User, UserSession
from app.domain.services.device_proof import normalize_public_key, valid_device_id

logger = get_logger("auth2")

PLACEHOLDER_DOMAIN = "phone.fyona.invalid"

MESSAGES = {
    "invalid_phone": ("رقم الهاتف غير صالح", "Invalid phone number."),
    "invalid_credentials": ("رقم الهاتف أو كلمة المرور غير صحيحة",
                            "Incorrect phone number or password."),
    "account_inactive": ("الحساب غير نشط. يرجى التواصل مع الدعم",
                         "This account is inactive. Please contact support."),
    "account_not_found": ("لا يوجد حساب مسجل بهذا الرقم", "No account is registered with this number."),
    "phone_taken": ("رقم الهاتف مسجل لحساب آخر. سجّل الدخول بكلمة المرور ثم اربط الحساب",
                    "This number belongs to another account. Sign in with your password, then link."),
    "same_phone": ("هذا هو رقمك الحالي", "This is already your number."),
    "weak_password": ("كلمة المرور يجب أن تكون 8 أحرف على الأقل",
                      "The password must be at least 8 characters."),
    "invalid_name": ("الاسم الكامل يجب أن يكون حرفين على الأقل",
                     "The full name must be at least 2 characters."),
    "invalid_device": ("بيانات الجهاز غير صالحة", "Invalid device data."),
    "invalid_device_proof": ("تعذر التحقق من هوية الجهاز. أعد المحاولة",
                             "Device verification failed. Please retry."),
    "device_not_trusted": ("هذا الجهاز غير موثوق", "This device is not trusted."),
    "device_revoked": ("تم إلغاء ثقة هذا الجهاز. سجّل الدخول من جديد",
                       "This device was revoked. Please sign in again."),
    "device_limit": ("وصلت إلى الحد الأقصى للأجهزة على هذا الحساب. سجّل الخروج من أحد أجهزتك",
                     "Device limit reached. Sign out of one of your devices first."),
    "verification_expired": ("انتهت صلاحية طلب التحقق. سجّل الدخول من جديد",
                             "The verification request expired. Please sign in again."),
    "invalid_social_token": ("ما قدرنا نكمل الدخول بهذا الحساب. حاول مرة ثانية", "We couldn't finish signing you in. Please try again."),
    "social_token_expired": ("انتهت مهلة الدخول. حاول مرة ثانية",
                             "Sign-in timed out. Please try again."),
    "social_nonce_mismatch": ("ما قدرنا نكمل الدخول بهذا الحساب. حاول مرة ثانية", "We couldn't finish signing you in. Please try again."),
    "jwks_unavailable": ("خدمة التحقق غير متاحة حالياً. حاول لاحقاً",
                         "Verification service unavailable. Please try later."),
    "invalid_nonce": ("انتهت صلاحية طلب التحقق من الجهاز. أعد المحاولة",
                      "The device challenge expired. Please retry."),
    "identity_linked": ("حساب Google أو Apple هذا مربوط بحساب FYONA ثاني", "This Google or Apple account is linked to another FYONA account."),
    "provider_not_supported": ("طريقة الدخول غير مدعومة", "Sign-in method not supported."),
    "not_primary": ("هذا الإجراء متاح من الجهاز الرئيسي فقط", "Only the primary device can do this."),
    "no_primary_device": ("لا يوجد جهاز رئيسي آخر يستقبل الرمز. أدخل كلمة المرور الحالية أو استخدم «نسيت كلمة المرور» برقم الهاتف",
                          "No other primary device can receive the code. Use the current password or reset it by phone."),
    "cannot_revoke_primary": ("لا يمكن إلغاء الجهاز الرئيسي. انقل صفة الرئيسي أولاً",
                              "The primary device cannot be revoked. Transfer primary first."),
    "device_not_found": ("الجهاز غير موجود", "Device not found."),
    "approval_not_found": ("طلب الموافقة غير موجود أو انتهى", "Approval request not found or expired."),
    "transfer_not_found": ("لا يوجد طلب نقل قيد الانتظار", "No pending transfer."),
    "reauth_required": ("أدخل كلمة المرور أو أكد هويتك من جهاز موثوق",
                        "Enter your password or confirm from a trusted device."),
    "already_primary": ("هذا الجهاز هو الرئيسي بالفعل", "This device is already primary."),
    "gone": ("هذه الطريقة لم تعد مدعومة. حدّث التطبيق", "This method is no longer supported. Update the app."),
    "rate_limited": ("تجاوزت عدد المحاولات المسموح. حاول لاحقاً",
                     "Too many attempts. Please try again later."),
    "verification_not_needed": ("توثيق الرقم يتم بعد تأكيد اشتراك مدفوع",
                                "The number is verified once a paid subscription is confirmed."),
    "already_verified": ("رقم هذا الحساب موثق بالفعل", "This account's number is already verified."),
}


class AuthError(Exception):
    def __init__(self, code: str, status: int = 400, retry_after: Optional[int] = None,
                 extra: Optional[dict] = None):
        self.code = code
        self.status = status
        self.retry_after = retry_after
        self.extra = extra or {}
        super().__init__(code)

    def detail(self) -> dict:
        ar, en = MESSAGES.get(self.code, (self.code, self.code))
        d = {"code": self.code, "message_ar": ar, "message_en": en}
        if self.retry_after is not None:
            d["retry_after"] = int(self.retry_after)
        d.update(self.extra)
        return d


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def _aw(dt: Optional[datetime]) -> Optional[datetime]:
    if dt is not None and dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt


def is_placeholder_email(email: Optional[str]) -> bool:
    return bool(email) and email.lower().endswith(".fyona.invalid")


def placeholder_email(user_id: UUID) -> str:
    return f"u-{user_id.hex}@{PLACEHOLDER_DOMAIN}"


def normalize(phone: Optional[str]) -> PhoneInfo:
    try:
        return normalize_phone(phone or "")
    except ValueError as exc:
        raise AuthError("invalid_phone") from exc


def check_password_policy(password: Optional[str]) -> str:
    if not password or len(password) < 8 or len(password) > 128:
        raise AuthError("weak_password")
    return password


def check_name(name: Optional[str]) -> str:
    clean = " ".join((name or "").split())
    if len(clean) < 2 or len(clean) > 200:
        raise AuthError("invalid_name")
    return clean


def parse_device(raw: Optional[dict]) -> dict:
    """Validated device payload: {id, public_key, key_fp, name, model, ...}."""
    if not isinstance(raw, dict):
        raise AuthError("invalid_device")
    device_id = str(raw.get("id") or raw.get("device_id") or "").strip()
    if not valid_device_id(device_id):
        raise AuthError("invalid_device")
    try:
        pk, fp = normalize_public_key(str(raw.get("public_key") or ""))
    except ValueError as exc:
        raise AuthError("invalid_device") from exc

    def s(key: str, n: int) -> Optional[str]:
        value = raw.get(key)
        if value is None:
            return None
        value = " ".join(str(value).split())[:n]
        return value or None

    return {"id": device_id, "public_key": pk, "key_fp": fp, "name": s("name", 100),
            "model": s("model", 100), "os": s("os", 30), "os_version": s("os_version", 50),
            "app_version": s("app_version", 40)}


def locale_of(request_locale: Optional[str], accept: Optional[str]) -> str:
    raw = (request_locale or accept or "ar").strip().lower()
    return "en" if raw.startswith("en") else "ar"


# ── Signed short-lived tokens (verification_id / social_session) ──
def make_token(kind: str, data: dict, ttl_seconds: int) -> str:
    now = utcnow()
    payload = {**data, "type": kind, "iat": now, "exp": now + timedelta(seconds=ttl_seconds),
               "jti": uuid4().hex}
    return jwt.encode(payload, settings.JWT_SECRET_KEY, algorithm=settings.JWT_ALGORITHM)


def read_token(kind: str, token: Optional[str]) -> dict:
    try:
        payload = jwt.decode(token or "", settings.JWT_SECRET_KEY,
                             algorithms=[settings.JWT_ALGORITHM])
    except JWTError as exc:
        raise AuthError("verification_expired", 401) from exc
    if payload.get("type") != kind:
        raise AuthError("verification_expired", 401)
    return payload


# ── Users ──
async def user_by_phone(db: AsyncSession, e164: str) -> Optional[User]:
    return (await db.execute(select(User).where(User.phone_e164 == e164))).scalar_one_or_none()


async def phone_in_use(db: AsyncSession, e164: str, except_user: Optional[UUID] = None) -> bool:
    """Only a VERIFIED phone owns a number."""
    q = select(User.id).where(User.phone_e164 == e164)
    if except_user is not None:
        q = q.where(User.id != except_user)
    return (await db.execute(q.limit(1))).first() is not None


async def release_unverified_phone(db: AsyncSession, e164: str, owner: UUID) -> None:
    """A verified owner wins over stale unverified copies (legacy column)."""
    await db.execute(update(User).where(
        User.phone == e164, User.id != owner, User.phone_e164.is_(None)).values(phone=None))


def apply_verified_phone(user: User, info: PhoneInfo, now: datetime) -> None:
    user.phone_e164 = info.e164
    user.phone = info.e164
    user.phone_country = info.country
    user.phone_calling_code = info.country_code
    user.phone_type = info.number_type
    user.phone_carrier = info.carrier
    user.phone_verified_at = now
    if user.phone_added_at is None:
        user.phone_added_at = now
    user.phone_updated_at = now


def _since() -> Optional[datetime]:
    raw = settings.AUTH_VERIFY_AFTER_PAYMENT_SINCE
    if not raw:
        return None
    try:
        value = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
    except ValueError:
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def verification_pending(user: User) -> bool:
    """The account signed up without a code (owner, 04-12) and its number is
    not verified yet. Older accounts are never put back behind a code."""
    if user is None or user.phone_verified_at is not None:
        return False
    # An account whose number was reclaimed by its real owner has none left
    # (but had one: phone_added_at): it stays behind verification until it
    # proves a number of its own. Accounts that never had a number of their
    # own (employees) are not concerned.
    if not user.phone_e164 and user.phone_added_at is None:
        return False
    since = _since()
    created = user.created_at
    if since is None or created is None:
        return False
    if created.tzinfo is None:
        created = created.replace(tzinfo=timezone.utc)
    return created >= since


def store_review_account(user: Optional[User]) -> bool:
    """The account Google/Apple reviewers sign in with (owner, 11-12): signs
    in on any new device without a code and is never refused for the device
    cap. Its number is listed only in the server's environment
    (STORE_REVIEW_PHONES, comma separated E.164), never in the code or app."""
    import os
    phones = {p.strip() for p in os.environ.get("STORE_REVIEW_PHONES", "").split(",") if p.strip()}
    return bool(user is not None and user.phone_e164 and user.phone_e164 in phones)


async def prepare_store_review_account(db: AsyncSession, user: Optional[User]) -> None:
    """Keep the reviewers' account ready on every sign-in (owner, 11-12): number
    counted as verified, both sections (Premium) running for at least 30 more
    days, usage «both» so no choice screen. Only for STORE_REVIEW_PHONES."""
    if not store_review_account(user):
        return
    from app.domain.services.section_entitlements import activate, active_subscriptions, aware

    now = utcnow()
    if user.phone_verified_at is None:
        user.phone_verified_at = now
    user.preferred_usage_mode = "both"
    org = await db.get(Organization, user.organization_id) if user.organization_id else None
    if org is not None:
        current = active_subscriptions(org, now).get("premium")
        end = aware(current.get("end_date")) if current else None
        if end is None or end - now < timedelta(days=30):
            activate(org, "premium", days=365, now=now)
            logger.info("store_review_account_renewed", user_id=str(user.id))
    await db.flush()


def paid_sections(org) -> set[str]:
    """Sections with a PAID subscription now (a trial is not one)."""
    if org is None:
        return set()
    from app.domain.services.section_entitlements import active_subscriptions

    active = active_subscriptions(org)
    if "premium" in active:
        return {"personal", "business"}
    return {key for key in active if key in ("personal", "business")}


async def create_account(db: AsyncSession, auth_service, *, full_name: str, info: PhoneInfo,
                         password_hash: Optional[str], locale: str, auth_provider: str,
                         email: Optional[str] = None, email_verified: bool = False,
                         phone_verified: bool = True) -> User:
    now = utcnow()
    user_id = uuid4()
    base_slug = "".join(c for c in full_name.lower().replace(" ", "-") if c.isalnum() or c == "-")
    # The business shows the user's own name only (owner, 04-12: no «منظمة»).
    org = Organization(name=full_name.strip() or full_name, slug=f"{base_slug or 'u'}-{uuid4().hex[:8]}")
    db.add(org)
    await db.flush()
    use_email = None
    if email:
        clash = (await db.execute(select(User.id).where(User.email == email.lower()))).first()
        use_email = None if clash else email.lower()
    user = User(id=user_id, organization_id=org.id, full_name=full_name,
                email=use_email or placeholder_email(user_id), password_hash=password_hash,
                auth_provider=auth_provider, role="owner",
                email_verified=bool(use_email and email_verified),
                preferred_language=locale, preferred_usage_mode="personal", status="active")
    apply_verified_phone(user, info, now)
    if phone_verified:
        await release_unverified_phone(db, info.e164, user_id)
    else:
        # Signed up without a code: the number is the account's sign-in name
        # but not proven yet (verified after a paid subscription).
        user.phone_verified_at = None
    user.created_at = now
    db.add(user)
    await db.flush()
    await auth_service._create_default_roles(org)
    logger.info("auth2_account_created", user_id=str(user_id), provider=auth_provider)
    return user


async def unverified_holder(db: AsyncSession, e164: str,
                            except_user: Optional[UUID] = None) -> Optional[User]:
    """The account holding [e164] WITHOUT having proved it (signed up
    without a code, number not verified) — the only kind a proof may take
    the number from. A verified or older account is never returned."""
    q = select(User).where(User.phone_e164 == e164)
    if except_user is not None:
        q = q.where(User.id != except_user)
    holder = (await db.execute(q.limit(1))).scalar_one_or_none()
    return holder if holder is not None and verification_pending(holder) else None


async def release_number(db: AsyncSession, auth_service, holder: User, now: datetime) -> None:
    """Take the number from an unverified holder (its data untouched; it
    signs out everywhere and must verify a number of its own)."""
    holder.phone_e164 = None
    holder.phone = None
    holder.phone_verified_at = None
    holder.phone_updated_at = now
    holder.tokens_valid_after = now
    await db.execute(update(AuthDevice).where(
        AuthDevice.user_id == holder.id, AuthDevice.revoked_at.is_(None)).values(revoked_at=now))
    await auth_service._session_repo.deactivate_all_for_user(holder.id)
    await db.flush()


async def reclaim_number(db: AsyncSession, auth_service, squatter: User, *, info: PhoneInfo,
                         password_hash: str, locale: str, now: datetime) -> User:
    """The real owner of a number proved it (a code reached it) while an
    UNVERIFIED account, made on another device, holds it (owner, 04-12).

    Typing a number never proved owning it, so the number goes to whoever
    the code reached — but NOT that account's contents: the owner gets a new,
    empty account; the old one keeps its own data (never shown to the
    owner), loses the number and every session/device, and must verify a
    number of its own before any paid section opens."""
    await release_number(db, auth_service, squatter, now)  # free before the owner takes it
    owner = await create_account(db, auth_service, full_name="مستخدم FYONA", info=info,
                                 password_hash=password_hash, locale=locale,
                                 auth_provider="phone", phone_verified=True)
    logger.warning("auth2_number_reclaimed", old_user=str(squatter.id), new_user=str(owner.id))
    return owner


# ── Devices ──
async def get_device(db: AsyncSession, user_id: UUID, device_id: str) -> Optional[AuthDevice]:
    return (await db.execute(select(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.device_id == device_id))).scalar_one_or_none()


def device_is_trusted(dev: Optional[AuthDevice]) -> bool:
    return bool(dev and dev.trusted and dev.revoked_at is None)


async def trusted_devices(db: AsyncSession, user_id: UUID) -> list[AuthDevice]:
    return list((await db.execute(select(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.trusted.is_(True),
        AuthDevice.revoked_at.is_(None)))).scalars().all())


async def primary_device(db: AsyncSession, user_id: UUID) -> Optional[AuthDevice]:
    return (await db.execute(select(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.is_primary.is_(True)))).scalar_one_or_none()


async def trust_device(db: AsyncSession, user_id: UUID, dev_payload: dict, *,
                       ip: Optional[str], make_primary_if_none: bool = True) -> AuthDevice:
    now = utcnow()
    dev = await get_device(db, user_id, dev_payload["id"])
    if dev is None:
        dev = AuthDevice(user_id=user_id, device_id=dev_payload["id"], created_at=now)
        db.add(dev)
    dev.public_key = dev_payload["public_key"]
    dev.key_fingerprint = dev_payload["key_fp"]
    for field in ("name", "model", "os", "os_version", "app_version"):
        if dev_payload.get(field):
            setattr(dev, field, dev_payload[field])
    dev.trusted = True
    dev.trusted_at = now
    dev.revoked_at = None
    dev.last_seen = now
    dev.last_ip = ip
    await db.flush()
    if make_primary_if_none:
        current = await primary_device(db, user_id)
        if current is None or not device_is_trusted(current):
            await set_primary(db, user_id, dev)
    return dev


async def set_primary(db: AsyncSession, user_id: UUID, dev: AuthDevice) -> None:
    await db.execute(update(AuthDevice).where(
        AuthDevice.user_id == user_id, AuthDevice.id != dev.id).values(is_primary=False))
    await db.flush()
    dev.is_primary = True
    await db.flush()
    await sync_session_primary(db, user_id)


async def sync_session_primary(db: AsyncSession, user_id: UUID) -> None:
    prim = await primary_device(db, user_id)
    if prim is None:
        return
    rows = list((await db.execute(select(UserSession).where(
        UserSession.user_id == user_id, UserSession.is_active.is_(True)))).scalars().all())
    target = next((s for s in rows if s.fingerprint == prim.device_id), None)
    if target is None:
        return
    for s in rows:
        if s.is_primary and s.id != target.id:
            s.is_primary = False
    await db.flush()
    if not target.is_primary:
        target.is_primary = True
        await db.flush()


async def kill_device_sessions(db: AsyncSession, user_id: UUID, device_id: str) -> list[UUID]:
    rows = list((await db.execute(select(UserSession).where(
        UserSession.user_id == user_id, UserSession.fingerprint == device_id,
        UserSession.is_active.is_(True)))).scalars().all())
    for s in rows:
        s.is_active = False
        s.is_primary = False
    await db.flush()
    return [s.id for s in rows]


async def revoke_device(db: AsyncSession, dev: AuthDevice) -> list[UUID]:
    now = utcnow()
    dev.trusted = False
    dev.revoked_at = now
    dev.is_primary = False
    await db.flush()
    killed = await kill_device_sessions(db, dev.user_id, dev.device_id)
    await db.execute(update(PrimaryTransfer).where(
        PrimaryTransfer.user_id == dev.user_id, PrimaryTransfer.status == "pending",
        PrimaryTransfer.to_device_id == dev.device_id,
    ).values(status="cancelled", resolved_at=now, resolved_by="revoked"))
    logger.info("auth2_device_revoked", user_id=str(dev.user_id))
    return killed


def device_view(dev: AuthDevice, current_device_id: Optional[str] = None) -> dict:
    return {
        "device_id": dev.device_id,
        "name": dev.custom_name or dev.name,
        "model": dev.model,
        "os": dev.os,
        "os_version": dev.os_version,
        "app_version": dev.app_version,
        "is_primary": bool(dev.is_primary),
        "trusted": device_is_trusted(dev),
        "revoked": dev.revoked_at is not None,
        "last_seen": _aw(dev.last_seen).isoformat() if dev.last_seen else None,
        "created_at": _aw(dev.created_at).isoformat() if dev.created_at else None,
        "current": bool(current_device_id and dev.device_id == current_device_id),
    }


# ── Primary transfers (recovery) ──
async def apply_due_primary_transfers(db: Optional[AsyncSession] = None) -> int:
    from app.domain.services.otp import engine as _engine

    async def _run(session: AsyncSession) -> int:
        now = utcnow()
        rows = list((await session.execute(select(PrimaryTransfer).where(
            PrimaryTransfer.status == "pending", PrimaryTransfer.apply_at <= now))).scalars().all())
        done = 0
        for t in rows:
            dev = await get_device(session, t.user_id, t.to_device_id)
            if device_is_trusted(dev):
                await set_primary(session, t.user_id, dev)
                t.status = "applied"
                done += 1
            else:
                t.status = "cancelled"
                t.resolved_by = "target_untrusted"
            t.resolved_at = now
        await session.commit()
        return done

    if db is not None:
        return await _run(db)
    async with _engine._factory() as session:
        return await _run(session)
