"""Peer relay between a merchant and a linked customer/supplier account.

After the link is accepted (online, once), every debt update the merchant
records and every chat message either side writes is saved on the author's
device first. The device hands it here; the relay carries it to the other
side's devices (and the author's other devices), sends the usual
notification, and deletes the payload once every destination stored it (or
after RETENTION). Nothing is kept.

Security round 06-12: debt copies are end-to-end encrypted. Each receiving
device registers an X25519 public key; the merchant's phone seals the copy
for exactly those devices (see lib/core/security/peer_sealed_box.dart). The
relay only checks the envelope's shape and carries ciphertext it cannot read.
A debt copy goes to the linked customer's/supplier's devices only — never to
the merchant's employees (who may lack the permission to see debts).
"""

from __future__ import annotations

import base64
import binascii
from datetime import datetime, timedelta, timezone
import json
from typing import Iterable
from uuid import UUID, uuid4

from sqlalchemy import (BigInteger, Column, JSON, LargeBinary, MetaData, String,
                        Table, Uuid, delete, select, text, update)
from sqlalchemy.ext.asyncio import AsyncConnection

metadata = MetaData()

RETENTION = timedelta(days=90)
MAX_PAYLOAD = 2 * 1024 * 1024
KINDS = frozenset({"debt_snapshot", "chat", "chat_receipt"})

devices = Table(
    "business_peer_devices", metadata,
    Column("device_id", Uuid, primary_key=True),
    Column("user_id", Uuid, nullable=False, index=True),
    Column("last_seen_us", BigInteger, nullable=False),
    Column("public_key", String(64), nullable=True),
)

ENVELOPE_ALG = "X25519-HKDF-SHA256-A256GCM"

transit = Table(
    "business_peer_transit", metadata,
    Column("id", Uuid, primary_key=True),
    Column("link_id", Uuid, nullable=False, index=True),
    Column("kind", String(24), nullable=False),
    Column("from_user", Uuid, nullable=False),
    Column("from_device", Uuid, nullable=False),
    Column("payload", LargeBinary, nullable=False),
    Column("destinations", JSON, nullable=False),
    Column("acked", JSON, nullable=False),
    Column("created_us", BigInteger, nullable=False),
)


class PeerDenied(Exception):
    pass


def _now_us(now: datetime | None = None) -> int:
    return int((now or datetime.now(timezone.utc)).timestamp() * 1_000_000)


async def install(conn: AsyncConnection) -> None:
    await conn.run_sync(metadata.create_all)
    if conn.dialect.name == "postgresql":
        await conn.execute(text(
            "ALTER TABLE business_peer_devices ADD COLUMN IF NOT EXISTS public_key VARCHAR(64)"))


def _b64(value, size: int | None = None) -> bytes:
    if not isinstance(value, str) or len(value) > 4096:
        raise ValueError("Invalid envelope")
    try:
        raw = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("Invalid envelope") from exc
    if size is not None and len(raw) != size:
        raise ValueError("Invalid envelope")
    return raw


def public_key_or_none(value) -> str | None:
    if value is None:
        return None
    _b64(value, 32)
    return value


async def register(conn: AsyncConnection, *, user: UUID, device: UUID,
                   public_key: str | None = None) -> None:
    owner = await conn.scalar(select(devices.c.user_id).where(devices.c.device_id == device))
    if owner is not None and owner != user:
        raise PeerDenied
    values = {"last_seen_us": _now_us()}
    if public_key is not None:
        values["public_key"] = public_key_or_none(public_key)
    if owner is None:
        await conn.execute(devices.insert().values(device_id=device, user_id=user, **values))
    else:
        await conn.execute(update(devices).where(devices.c.device_id == device).values(**values))


async def recipient_keys(conn: AsyncConnection, *, user: UUID, device: UUID,
                         link_id: UUID) -> list[dict]:
    """The linked party's devices that can open a sealed debt copy. Only the
    merchant side may ask (only it publishes debts)."""
    owner = await conn.scalar(select(devices.c.user_id).where(devices.c.device_id == device))
    if owner != user:
        raise PeerDenied
    merchants, party, link = await _sides(conn, link_id)
    if user not in merchants and not await _active_employee(conn, link, user):
        raise PeerDenied
    rows = (await conn.execute(select(devices.c.device_id, devices.c.public_key).where(
        devices.c.user_id.in_(party), devices.c.public_key.is_not(None),
    ).order_by(devices.c.device_id))).all()
    return [{"device_id": str(d), "public_key": k} for d, k in rows]


def sealed_destinations(payload, allowed: set[str]) -> list[str]:
    """Validates a sealed envelope (shape only — the relay cannot read it) and
    returns the devices it is sealed for that may receive it."""
    if not isinstance(payload, dict) or payload.get("v") != 1 \
            or payload.get("alg") != ENVELOPE_ALG \
            or set(payload) != {"v", "alg", "n", "c", "k"}:
        raise ValueError("Invalid envelope")
    _b64(payload["n"], 12)
    if not isinstance(payload["c"], str) or len(payload["c"]) > MAX_PAYLOAD * 2:
        raise ValueError("Invalid envelope")
    try:
        base64.b64decode(payload["c"], validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("Invalid envelope") from exc
    keys = payload["k"]
    if not isinstance(keys, dict) or not keys or len(keys) > 64:
        raise ValueError("Invalid envelope")
    for device_id, wrap in keys.items():
        if not isinstance(wrap, dict) or set(wrap) != {"e", "n", "w"}:
            raise ValueError("Invalid envelope")
        UUID(device_id)
        _b64(wrap["e"], 32)
        _b64(wrap["n"], 12)
        _b64(wrap["w"], 48)
    return sorted(d for d in keys if d in allowed)


async def _sides(conn: AsyncConnection, link_id: UUID) -> tuple[list[UUID], list[UUID], dict]:
    """(merchant users, party users, link row) of an accepted link."""
    link = (await conn.execute(text("""
        SELECT id, merchant_org_id, external_user_id, party_kind, status
        FROM public.merchant_links WHERE id = :link
    """), {"link": link_id})).mappings().one_or_none()
    if link is None or link["status"] != "accepted" or link["external_user_id"] is None:
        raise PeerDenied
    merchants = list((await conn.execute(text("""
        SELECT id FROM public.users
        WHERE organization_id = :org AND status = 'active'
    """), {"org": link["merchant_org_id"]})).scalars().all())
    return merchants, [link["external_user_id"]], dict(link)


async def _active_employee(conn: AsyncConnection, link: dict, user: UUID) -> bool:
    """An active employee of the link's merchant (owner 07-12h: he may link
    a customer, so his phone publishes that customer's sealed debt copy)."""
    return bool(await conn.scalar(text("""
        SELECT 1 FROM public.branch_members
        WHERE organization_id = :org AND user_id = :user AND status = 'active'
        LIMIT 1
    """), {"org": link["merchant_org_id"], "user": user}))


async def push(conn: AsyncConnection, *, user: UUID, device: UUID, link_id: UUID,
               kind: str, op_id: UUID, payload) -> dict:
    if kind not in KINDS:
        raise ValueError("Unknown kind")
    data = (json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode()
            if isinstance(payload, (dict, list)) else base64.b64decode(payload))
    if not data or len(data) > MAX_PAYLOAD:
        raise ValueError("Invalid payload")
    merchants, party, link = await _sides(conn, link_id)
    # Owner 07-12h: a customer linked from an employee's phone gets his debts
    # from that phone — an ACTIVE employee of the merchant may publish debt
    # copies (sealed for the customer only). Employees never join the chat
    # audience: the conversation stays the merchant's and the customer's.
    employee = (kind == "debt_snapshot" and user not in merchants
                and await _active_employee(conn, link, user))
    if user not in merchants and user not in party and not employee:
        raise PeerDenied
    if kind == "debt_snapshot" and user not in merchants and not employee:
        raise PeerDenied  # only the merchant publishes debts
    if await conn.scalar(select(transit.c.id).where(transit.c.id == op_id)):
        return {"id": str(op_id), "duplicate": True, "link": link}
    if kind == "debt_snapshot":
        # Sealed for the party's own devices only; never stored readable.
        keyed = {str(d) for d in (await conn.execute(select(devices.c.device_id).where(
            devices.c.user_id.in_(party), devices.c.public_key.is_not(None),
        ))).scalars().all()}
        audience = sealed_destinations(payload, keyed)
    else:
        users = merchants + party
        audience = [str(d) for d in (await conn.execute(select(devices.c.device_id).where(
            devices.c.user_id.in_(users), devices.c.device_id != device,
        ))).scalars().all()]
    if audience:
        await conn.execute(transit.insert().values(
            id=op_id, link_id=link_id, kind=kind, from_user=user, from_device=device,
            payload=data, destinations=sorted(audience), acked=[],
            created_us=_now_us(),
        ))
    recipients = party if (user in merchants or employee) else merchants
    return {"id": str(op_id), "duplicate": False, "link": link,
            "recipients": [str(r) for r in recipients]}


async def pull(conn: AsyncConnection, *, user: UUID, device: UUID,
               limit: int = 200) -> list[dict]:
    owner = await conn.scalar(select(devices.c.user_id).where(devices.c.device_id == device))
    if owner != user:
        raise PeerDenied
    await conn.execute(update(devices).where(devices.c.device_id == device)
                       .values(last_seen_us=_now_us()))
    rows = (await conn.execute(select(transit).order_by(transit.c.created_us)
                               .limit(2000))).mappings().all()
    out = []
    for row in rows:
        if str(device) in row["destinations"] and str(device) not in row["acked"]:
            out.append({"id": str(row["id"]), "link_id": str(row["link_id"]),
                        "kind": row["kind"], "from_user": str(row["from_user"]),
                        "created_us": row["created_us"],
                        "payload": base64.b64encode(row["payload"]).decode()})
            if len(out) >= limit:
                break
    return out


async def ack(conn: AsyncConnection, *, user: UUID, device: UUID,
              ids: Iterable[UUID]) -> int:
    owner = await conn.scalar(select(devices.c.user_id).where(devices.c.device_id == device))
    if owner != user:
        raise PeerDenied
    gone = 0
    for op_id in ids:
        row = (await conn.execute(select(transit).where(transit.c.id == op_id)
                                  .with_for_update())).mappings().one_or_none()
        if row is None or str(device) not in row["destinations"]:
            continue
        acked = set(row["acked"]) | {str(device)}
        if set(row["destinations"]) <= acked:
            await conn.execute(delete(transit).where(transit.c.id == op_id))
            gone += 1
        else:
            await conn.execute(update(transit).where(transit.c.id == op_id)
                               .values(acked=sorted(acked)))
    return gone


async def purge_expired(conn: AsyncConnection, *, now: datetime | None = None) -> int:
    cutoff = _now_us((now or datetime.now(timezone.utc)) - RETENTION)
    result = await conn.execute(delete(transit).where(transit.c.created_us < cutoff))
    return result.rowcount or 0


# The same user's own devices (no link): small device-to-device state such as
# Personal account types (جاري/توفير). Carried to the user's other devices
# and deleted once each stored it — never kept on the server.
SELF_KINDS = frozenset({"account_types", "account_types_request"})
MAX_SELF_PAYLOAD = 64 * 1024


async def push_self(conn: AsyncConnection, *, user: UUID, device: UUID,
                    kind: str, op_id: UUID, payload) -> dict:
    if kind not in SELF_KINDS:
        raise ValueError("Unknown kind")
    owner = await conn.scalar(select(devices.c.user_id).where(devices.c.device_id == device))
    if owner != user:
        raise PeerDenied
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode()
    if len(data) > MAX_SELF_PAYLOAD:
        raise ValueError("Invalid payload")
    if await conn.scalar(select(transit.c.id).where(transit.c.id == op_id)):
        return {"id": str(op_id), "duplicate": True, "destinations": 0}
    audience = [str(d) for d in (await conn.execute(select(devices.c.device_id).where(
        devices.c.user_id == user, devices.c.device_id != device,
    ))).scalars().all()]
    if audience:
        await conn.execute(transit.insert().values(
            id=op_id, link_id=user, kind=kind, from_user=user, from_device=device,
            payload=data, destinations=sorted(audience), acked=[],
            created_us=_now_us(),
        ))
    return {"id": str(op_id), "duplicate": False, "destinations": len(audience)}
