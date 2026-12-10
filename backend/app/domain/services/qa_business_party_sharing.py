"""QA-only, read-only publication of a linked party's Business debt.

The server assigns a sharing identity, not a Customer or Supplier record.
MerchantLink remains the consent record. Neither accepting nor publishing
can post an invoice, bank entry, payment, or Personal transaction.
"""
import json
from collections import defaultdict
from datetime import date
from decimal import Decimal
from uuid import UUID, uuid4

from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select, text

from app.core import qa_directory
from app.domain.entities.auth_entities import Organization
from app.domain.entities.merchant_entities import MerchantLink

_SHARES = "public.fyona_qa_business_party_shares"
_CURRENCY = r"^[A-Z]{3}(_[A-Z]{3})?$"


async def install(conn):
    await conn.execute(text(f"""
        CREATE TABLE IF NOT EXISTS {_SHARES} (
            id UUID PRIMARY KEY,
            organization_id UUID NOT NULL,
            branch_id UUID NOT NULL REFERENCES public.branches (id),
            kind VARCHAR(10) NOT NULL CHECK (kind IN ('customer', 'supplier')),
            party_key UUID NOT NULL,
            publisher_session_id UUID,
            revision BIGINT NOT NULL DEFAULT 0,
            snapshot JSONB,
            published_at TIMESTAMPTZ,
            UNIQUE (branch_id, kind, party_key)
        )
    """))
    from app.core.business_local_mode import retarget_branch_fk
    await conn.execute(text(retarget_branch_fk(_SHARES, "fyona_qa_business_party_shares_branch_id_fkey")))
    # Historical QA rows may still be read/revoked but cannot silently adopt
    # an arbitrary session as publisher, even after a new consent.
    await conn.execute(text(f"""
        ALTER TABLE {_SHARES} ADD COLUMN IF NOT EXISTS publisher_session_id UUID
    """))
    # Security round 06-12: readable debt copies are no longer kept on the
    # server (they travel sealed through the peer relay); erase old ones.
    await conn.execute(text(f"""
        UPDATE {_SHARES} SET snapshot = NULL, published_at = NULL
        WHERE snapshot IS NOT NULL OR published_at IS NOT NULL
    """))


async def _installed(db):
    # Installing source and installing the optional QA schema are independent.
    # Existing merchant links must keep working before the share table exists.
    return await db.scalar(
        text("SELECT to_regclass(:table) IS NOT NULL"), {"table": _SHARES}
    ) is True


async def available(db):
    return bool(qa_directory.INVITES) and await _installed(db)


class SharedOperation(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id: UUID
    number: str = Field(min_length=1, max_length=120)
    date: date
    currency: str = Field(pattern=_CURRENCY)
    total_minor: int = Field(ge=0, le=999999999999, strict=True)
    paid_minor: int = Field(ge=0, le=999999999999, strict=True)
    remaining_minor: int = Field(ge=0, le=999999999999, strict=True)


class SharedDebt(BaseModel):
    model_config = ConfigDict(extra="forbid")
    currency: str = Field(pattern=_CURRENCY)
    remaining_minor: int = Field(ge=0, le=9999999999999999, strict=True)
    paid_minor: int = Field(ge=0, le=9999999999999999, strict=True)


class ShareSnapshot(BaseModel):
    model_config = ConfigDict(extra="forbid")
    revision: int = Field(ge=0, strict=True)
    link_id: UUID
    generation: str = Field(min_length=1, max_length=40)
    debts: list[SharedDebt] = Field(max_length=100)
    operations: list[SharedOperation] = Field(max_length=200)


async def lock_organization(db, org):
    # Shared with the connected invitation transaction in QA so two concurrent
    # invitations cannot link the same recipient to different parties.
    await db.scalar(select(Organization.id).where(
        Organization.id == org).with_for_update())


async def _party(db, org, branch, kind, key, *, lock=False):
    return (await db.execute(text(f"""
        SELECT * FROM {_SHARES}
        WHERE organization_id = :org AND branch_id = :branch
          AND kind = :kind AND party_key = :key
        {'FOR UPDATE' if lock else ''}
    """), dict(org=org, branch=branch, kind=kind, key=key))).mappings().one_or_none()


async def _link(db, share, *, lock=False):
    q = select(MerchantLink).where(
        MerchantLink.party_id == share["id"],
        MerchantLink.merchant_org_id == share["organization_id"],
        MerchantLink.party_kind == share["kind"],
    )
    return await db.scalar(q.with_for_update().execution_options(populate_existing=True) if lock else q)


async def _locked_party(db, org, branch, kind, key):
    share = await _party(db, org, branch, kind, key)
    if share is None:
        return None, None
    # Link before projection everywhere. Recipient unlink takes the same
    # lock order so a publication cannot race consent or deadlock on it.
    link = await _link(db, share, lock=True)
    return await _party(db, org, branch, kind, key, lock=True), link


class PublisherChanged(ValueError):
    pass


async def _require_publisher(db, share, session_id):
    """Only the session that started the sharing publishes — while it is
    alive. Integration review 06-12: after the merchant signed out and in
    again (a new session), reinstalled or moved phone, the old session was
    gone for good and the customer's view froze forever (every publish and
    re-invite: 409). The owner's new session (the route already checked it
    is the owner's, on the device-ledger branch) takes over a DEAD one; a
    second LIVE session never does."""
    if session_id is None:
        raise PublisherChanged("نشر الدين يتطلب الجهاز الذي بدأ المشاركة")
    old = share["publisher_session_id"]
    if old == session_id:
        return share
    if old is not None:
        from datetime import datetime, timezone

        from app.domain.entities.auth_entities import UserSession

        row = await db.get(UserSession, old)
        expires = getattr(row, "expires_at", None)
        if expires is not None and expires.tzinfo is None:
            expires = expires.replace(tzinfo=timezone.utc)
        alive = row is not None and bool(row.is_active) and (
            expires is None or expires > datetime.now(timezone.utc))
        if alive:
            raise PublisherChanged("نشر الدين يتطلب الجهاز الذي بدأ المشاركة")
    taken = await db.execute(text(f"""
        UPDATE {_SHARES} SET publisher_session_id = :new
        WHERE id = :id AND publisher_session_id IS NOT DISTINCT FROM :old
    """), {"id": share["id"], "new": session_id, "old": old})
    if taken.rowcount != 1:
        raise PublisherChanged("نشر الدين يتطلب الجهاز الذي بدأ المشاركة")
    return {**share, "publisher_session_id": session_id}


def _generation(link):
    return link.created_at.isoformat() if link and link.created_at else None


def _info(share, link):
    if not link:
        return {"status": "none", "revision": 0}
    contact = {}
    if link.linked_via == "phone":
        contact["phone"] = link.phone
    elif link.linked_via == "code":
        contact["public_code"] = link.public_code
    return {
        "id": str(link.id), "status": link.status, "generation": _generation(link),
        "revision": share["revision"], "linked_via": link.linked_via, **contact,
    }


async def invite(db, org, branch, actor, session_id, kind, key, phone, code, country):
    from . import merchant_link_service as links

    await lock_organization(db, org)
    share, previous = await _locked_party(db, org, branch, kind, key)
    if share is None:
        from sqlalchemy.exc import IntegrityError
        try:
            # Savepoint: a refused insert (a branch that no longer exists)
            # answers 400 instead of a 500 (admin monitor 10-12).
            async with db.begin_nested():
                await db.execute(text(f"""
                    INSERT INTO {_SHARES} (id, organization_id, branch_id, kind, party_key, publisher_session_id)
                    VALUES (:share, :org, :branch, :kind, :key, :session)
                """), dict(share=uuid4(), org=org, branch=branch, kind=kind, key=key, session=session_id))
        except IntegrityError as exc:
            raise ValueError("الفرع غير موجود") from exc
        share = await _party(db, org, branch, kind, key, lock=True)
    share = await _require_publisher(db, share, session_id)
    target = await links.lookup_user(db, phone, code, country)
    if target is None or target.status != "active":
        raise ValueError("لا يوجد حساب نشط بهذا الرقم")
    if target.id == actor:
        raise ValueError("لا يمكنك دعوة حسابك")
    if await links.target_subscription_expired(db, target):
        raise ValueError(links.TARGET_EXPIRED)
    if previous and previous.status in ("pending", "accepted"):
        if previous.external_user_id == target.id:
            return _info(share, previous)  # Lost response / repeated tap.
        raise ValueError("توجد دعوة أو علاقة نشطة لهذا الطرف")
    result = await links._invite_authorized_party(
        db, org, actor, kind, share["id"], phone, code, country, target=target,
        rotate_consent_id=True,
    )
    # A new invitation must never expose a previous recipient's snapshot.
    await db.execute(text(f"""
        UPDATE {_SHARES} SET snapshot = NULL, published_at = NULL,
          revision = revision + 1 WHERE id = :id
    """), {"id": share["id"]})
    current = await _party(db, org, branch, kind, key)
    return {**_info(current, await _link(db, current)), "_push": result.get("_push")}


async def status(db, org, branch, kind, key):
    share = await _party(db, org, branch, kind, key)
    return _info(share, await _link(db, share) if share else None)


async def revoke(db, org, branch, kind, key):
    share, link = await _locked_party(db, org, branch, kind, key)
    if share is None:
        return {"status": "revoked"}
    if link is not None and link.status in ("pending", "accepted"):
        from .merchant_link_service import audit, _now
        link.status = "revoked"
        link.responded_at = _now()
        await audit(db, org, "merchant_link", link.id, "unlink_merchant", link.invited_by)
    if link is not None:
        await clear_publication(db, link)
    return {"status": "revoked"}


async def clear_publication(db, link):
    """Caller holds this link lock; retire only the projection for consent."""
    await db.execute(text(f"""
        UPDATE {_SHARES} SET snapshot = NULL, published_at = NULL, revision = revision + 1
        WHERE id = :id AND organization_id = :org AND kind = :kind AND snapshot IS NOT NULL
    """), {"id": link.party_id, "org": link.merchant_org_id, "kind": link.party_kind})


class StalePublication(ValueError):
    pass


async def publish(db, org, branch, session_id, kind, key, data):
    """Retired (security round 06-12): see the API route."""
    raise StalePublication("تُرسل نسخة الديون مشفّرة بين الأجهزة مباشرة")


async def is_share(db, link):
    # A disabled QA share must not be mistaken for a write-capable legacy link.
    if not await _installed(db):
        return False
    return bool(await db.scalar(text(f"""
        SELECT 1 FROM {_SHARES}
        WHERE id = :id AND organization_id = :org AND kind = :kind
    """), {"id": link.party_id, "org": link.merchant_org_id, "kind": link.party_kind}))


async def authorized_recipient_read(db, link, *, require_accepted=True):
    # Recheck recipient, active branch and current grant in the SAME read as
    # the snapshot: a revoked or replaced invitation must not disclose data.
    # The share exists only if the merchant's device-ledger branch created it
    # (fenced at /business/party-sharing). Here: the same link, an active
    # branch and owner, the addressed recipient, the expected state.
    row = (await db.execute(text(f"""
        SELECT s.snapshot, s.published_at, owner_user.id AS owner_id,
          owner_user.email AS owner_email, owner_user.organization_id AS owner_org,
          owner_user.role AS owner_role, owner_user.status AS owner_status,
          owner_user.created_at AS owner_created
        FROM {_SHARES} s
        JOIN public.branches b ON b.id = s.branch_id AND b.organization_id = s.organization_id
        JOIN public.merchant_links l ON l.party_id = s.id
           AND l.merchant_org_id = s.organization_id AND l.party_kind = s.kind
        JOIN public.users owner_user ON owner_user.id = l.invited_by
          AND owner_user.organization_id = s.organization_id
          AND owner_user.role = 'owner' AND owner_user.status = 'active'
        JOIN public.users recipient ON recipient.id = l.external_user_id AND recipient.status = 'active'
        WHERE l.id = :link AND l.external_user_id = :user
           AND b.is_active IS TRUE AND b.is_archived IS FALSE
          AND l.status = :status
    """), {"link": link.id, "user": link.external_user_id,
           "status": "accepted" if require_accepted else "pending"})).mappings().one_or_none()
    from types import SimpleNamespace
    from app.core import business_local_mode
    # Still only for invited (QA) merchants: losing the allowlist discloses
    # nothing, even for an already accepted share.
    if row is None or not business_local_mode.enabled_for(SimpleNamespace(
            id=row["owner_id"], email=row["owner_email"],
            organization_id=row["owner_org"], role=row["owner_role"],
            status=row["owner_status"],
            # Needed by the «new accounts» rule: without it every merchant
            # who is not on the invite list was refused here (07-12).
            created_at=row["owner_created"])):
        raise ValueError("الربط غير متاح")
    return row


def _money(minor):
    return str(Decimal(minor).scaleb(-2))


def debt_rows(snapshot):
    return [{"currency": d["currency"], "debt": _money(d["remaining_minor"])}
            for d in (snapshot or {}).get("debts", []) if d["remaining_minor"]]


def operations(snapshot, kind, date_from=None, date_to=None):
    rows = []
    for op in (snapshot or {}).get("operations", []):
        if (date_from and op["date"] < date_from) or (date_to and op["date"] > date_to):
            continue
        rows.append({
            **{k: op[k] for k in ("id", "number", "date", "currency")},
            "type": "sale" if kind == "customer" else "purchase",
            "total": _money(op["total_minor"]), "paid": _money(op["paid_minor"]),
            "remaining": _money(op["remaining_minor"]),
            "status": ("paid" if not op["remaining_minor"] else
                       "partial" if op["paid_minor"] else "open"),
            "group_id": None,
        })
    return rows


def overview(row, link, display_currency, date_from=None, date_to=None):
    published = row["snapshot"]
    individual = operations(published, link.party_kind, date_from, date_to)
    remaining = defaultdict(Decimal)
    paid = defaultdict(Decimal)
    if date_from or date_to:
        for op in individual:
            remaining[op["currency"]] += Decimal(op["remaining"])
            paid[op["currency"]] += Decimal(op["paid"])
    else:
        for op in (published or {}).get("debts", []):
            remaining[op["currency"]] += Decimal(_money(op["remaining_minor"]))
            paid[op["currency"]] += Decimal(_money(op["paid_minor"]))
    display = (display_currency or next(iter(remaining), "SAR")).upper()
    gaps = sorted(c for c in remaining.keys() | paid.keys()
                  if c != display and (remaining[c] or paid[c]))
    ready = published is not None and not gaps
    return {
        "link_id": str(link.id), "kind": link.party_kind,
        "display_currency": display, "published_at": row["published_at"],
        "display_total": str(remaining[display]) if ready else None,
        "paid_total": str(paid[display]) if ready else None,
        "remaining_total": str(remaining[display]) if ready else None,
        "grand_total": str(remaining[display] + paid[display]) if ready else None,
        "fx_missing": gaps, "rates": [], "groups": [],
        "per_currency": [{"currency": c, "total": str(v)}
                         for c, v in sorted(remaining.items()) if v],
        "individual": individual, "operations": individual,
    }
