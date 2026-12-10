"""Business relay: the server is a mailbox and a sequencer, never a store.

Every Business write is committed on the device that made it. The device then
hands the operation here. The relay:

* stamps it with the next sequence number of the organization (arrival order —
  "the first one to reach the server wins" is decided by this number on every
  device, without the server knowing any balance);
* keeps one inbox row per destination replica (every other device that works
  on the branch);
* deletes the operation the moment the last destination acknowledged it, or
  after RETENTION days, flagging the replicas that missed it for a resync.

A replica is one local Business database (one install of the app for one
account/organization). It is stable across logins, unlike a JWT session.
Payloads are opaque JSON bytes: the relay never reads Business data.
"""

from __future__ import annotations

import base64
from datetime import datetime, timedelta, timezone
import json
from typing import Iterable
from uuid import UUID, uuid4

from sqlalchemy import (BigInteger, Boolean, Column, Index, LargeBinary,
                        MetaData, String, Table, Uuid, delete, func, insert,
                        select, text, update)
from sqlalchemy.ext.asyncio import AsyncConnection

metadata = MetaData()

RETENTION = timedelta(days=90)
# A legacy branch moved onto a device can be one large operation.
MAX_PAYLOAD = 16 * 1024 * 1024
MAX_SNAPSHOT = 48 * 1024 * 1024
MAX_BATCH = 200
# How often an idle pull refreshes the replica's «last seen» (µs).
SEEN_EVERY_US = 60 * 1_000_000
OP_KINDS = frozenset({"ops"})
CONTROL_KINDS = frozenset({"snapshot_request", "snapshot", "reset"})

replicas = Table(
    "business_relay_replicas", metadata,
    Column("id", Uuid, primary_key=True),
    Column("organization_id", Uuid, nullable=False, index=True),
    Column("user_id", Uuid, nullable=False),
    Column("session_id", Uuid, nullable=True),
    Column("created_us", BigInteger, nullable=False),
    Column("last_seen_us", BigInteger, nullable=False),
    Column("resync_required", Boolean, nullable=False, default=False),
    Column("retired", Boolean, nullable=False, default=False),
)

heads = Table(
    "business_relay_heads", metadata,
    Column("organization_id", Uuid, primary_key=True),
    Column("last_seq", BigInteger, nullable=False),
)

ops = Table(
    "business_relay_ops", metadata,
    Column("id", Uuid, primary_key=True),
    Column("organization_id", Uuid, nullable=False),
    Column("branch_id", Uuid, nullable=True),
    # Control messages (snapshot hand-over) are not part of the ordered log.
    Column("seq", BigInteger, nullable=True),
    Column("kind", String(32), nullable=False),
    Column("replica_id", Uuid, nullable=False),
    Column("actor_user_id", Uuid, nullable=False),
    Column("payload", LargeBinary, nullable=False),
    Column("created_us", BigInteger, nullable=False),
    Index("business_relay_ops_org_seq", "organization_id", "seq", unique=True),
)

inbox = Table(
    "business_relay_inbox", metadata,
    Column("op_id", Uuid, primary_key=True),
    Column("replica_id", Uuid, primary_key=True),
    Index("business_relay_inbox_replica", "replica_id"),
)


class RelayAccessDenied(Exception):
    pass


class RelayInvalid(ValueError):
    pass


class RelayRevoked(Exception):
    """The author no longer works in this organization/branch: what it did
    offline after losing access is not carried to anyone."""


def _now_us(now: datetime | None = None) -> int:
    return int((now or datetime.now(timezone.utc)).timestamp() * 1_000_000)


async def _user_can_use_branch(conn: AsyncConnection, org: UUID, user: UUID,
                               branch: UUID | None) -> bool:
    """Members of the organization, and employees whose active membership
    covers the branch."""
    own = await conn.scalar(text("""
        SELECT 1 FROM public.users u
        WHERE u.id = :user AND u.organization_id = :org AND u.status = 'active'
    """), {"user": user, "org": org})
    if own:
        # Branches are born on the owner's devices: the server may not hold a
        # row for them, and does not need one.
        return True
    if not await _has_members(conn):
        return False
    row = (await conn.execute(text("""
        SELECT m.branch_ids, m.all_branches FROM public.branch_members m
        JOIN public.users u ON u.id = m.user_id
        WHERE m.user_id = :user AND m.organization_id = :org
          AND m.status = 'active' AND u.status = 'active'
    """), {"user": user, "org": org})).first()
    if row is None:
        return False
    if branch is None or row.all_branches:
        return True
    try:
        return str(branch) in {str(b) for b in json.loads(row.branch_ids or "[]")}
    except ValueError:
        return False


# Tables that exist stay: once seen, not asked again on every operation.
_present: set[str] = set()


async def _table_exists(conn: AsyncConnection, name: str) -> bool:
    if name in _present:
        return True
    found = await conn.scalar(text("SELECT to_regclass(:t) IS NOT NULL"), {"t": f"public.{name}"}) is True
    if found:
        _present.add(name)
    return found


async def _has_members(conn: AsyncConnection) -> bool:
    return await _table_exists(conn, "branch_members")


async def _replica(conn: AsyncConnection, org: UUID, user: UUID,
                   replica_id: UUID, *, lock: bool = False):
    query = select(replicas).where(
        replicas.c.id == replica_id,
        replicas.c.organization_id == org,
        replicas.c.user_id == user,
        replicas.c.retired.is_(False),
    )
    row = (await conn.execute(query.with_for_update() if lock else query)
           ).mappings().one_or_none()
    if row is None:
        raise RelayAccessDenied
    return row


async def register(conn: AsyncConnection, *, org: UUID, user: UUID,
                   session: UUID | None, replica_id: UUID,
                   now: datetime | None = None) -> dict:
    """Bind a local database to this account. A brand-new replica of an
    organization that other live replicas already work in must first receive a
    snapshot (the server has nothing to give it)."""
    if not await _user_can_use_branch(conn, org, user, None):
        raise RelayAccessDenied
    stamp = _now_us(now)
    # One registration at a time per device id (admin monitor 10-12: a new
    # phone that registered twice at the same instant found no row to lock,
    # so both inserted and the second answered 500). The second now waits
    # and takes the "already registered" path.
    if conn.dialect.name == "postgresql":
        await conn.execute(text("SELECT pg_advisory_xact_lock(hashtextextended(:k, 6194))"),
                           {"k": "business-replica:" + str(replica_id)})
    existing = (await conn.execute(select(replicas).where(
        replicas.c.id == replica_id,
    ).with_for_update())).mappings().one_or_none()
    if existing is not None:
        if existing["organization_id"] != org or existing["user_id"] != user:
            raise RelayAccessDenied
        # A device that was retired (logged out, removed) and comes back has
        # missed what was carried meanwhile: it rejoins with a full copy.
        resync = existing["resync_required"] or existing["retired"]
        await conn.execute(update(replicas).where(replicas.c.id == replica_id)
                           .values(session_id=session, last_seen_us=stamp,
                                   retired=False, resync_required=resync))
    else:
        others = await conn.scalar(select(func.count()).select_from(replicas)
                                   .where(replicas.c.organization_id == org,
                                          replicas.c.retired.is_(False)))
        resync = bool(others)
        await conn.execute(insert(replicas).values(
            id=replica_id, organization_id=org, user_id=user,
            session_id=session, created_us=stamp, last_seen_us=stamp,
            resync_required=resync, retired=False,
        ))
    head = await conn.scalar(select(heads.c.last_seq)
                             .where(heads.c.organization_id == org)) or 0
    return {"replica_id": str(replica_id), "resync_required": resync,
            "head": head}


async def _destinations(conn: AsyncConnection, org: UUID, branch: UUID | None,
                        exclude: UUID, access: dict | None = None) -> list[UUID]:
    rows = (await conn.execute(select(replicas.c.id, replicas.c.user_id).where(
        replicas.c.organization_id == org,
        replicas.c.retired.is_(False),
        replicas.c.id != exclude,
    ))).all()
    out = []
    for rid, uid in rows:
        if await _can_use(conn, org, uid, branch, access):
            out.append(rid)
    return sorted(out, key=str)


async def _can_use(conn: AsyncConnection, org: UUID, user: UUID, branch: UUID | None,
                   access: dict | None) -> bool:
    """_user_can_use_branch, asked once per user and branch within one push
    (one transaction: the answer cannot change in between)."""
    if access is None:
        return await _user_can_use_branch(conn, org, user, branch)
    key = (user, branch)
    if key not in access:
        access[key] = await _user_can_use_branch(conn, org, user, branch)
    return access[key]


async def _next_seq(conn: AsyncConnection, org: UUID) -> int:
    """One statement: the row lock keeps arrival order, and the first two
    operations of a new organization can no longer both try to create the
    counter (HTTP 500, stress test 03-12)."""
    return await conn.scalar(text("""
        INSERT INTO business_relay_heads (organization_id, last_seq) VALUES (:org, 1)
        ON CONFLICT (organization_id)
        DO UPDATE SET last_seq = business_relay_heads.last_seq + 1
        RETURNING last_seq
    """), {"org": org})


async def _forget_if_delivered(conn: AsyncConnection, org: UUID, op_id: UUID) -> bool:
    """Delete an operation once no device waits for it any more. The row is
    locked first: two devices acknowledging the same operation at the same
    moment each still saw the other's inbox row, and the payload stayed until
    the retention (stress test 03-12). The second one now waits, then sees
    the first one's commit."""
    row = (await conn.execute(select(ops.c.seq).where(
        ops.c.id == op_id, ops.c.organization_id == org).with_for_update())).first()
    if row is None:
        return False
    left = await conn.scalar(select(func.count()).select_from(inbox)
                             .where(inbox.c.op_id == op_id))
    if left:
        return False
    await _forget(conn, org, op_id, row.seq)
    return True


async def push(conn: AsyncConnection, *, org: UUID, user: UUID,
               replica_id: UUID, items: Iterable[dict],
               now: datetime | None = None) -> list[dict]:
    """Sequence operations in arrival order. Idempotent by operation id: a
    retried push returns the original sequence number."""
    source = await _replica(conn, org, user, replica_id)
    stamp = _now_us(now)
    result = []
    access: dict = {}
    for item in list(items)[:MAX_BATCH]:
        op_id = UUID(str(item["id"]))
        kind = str(item.get("kind") or "ops")
        if kind not in OP_KINDS:
            raise RelayInvalid("Unknown operation kind")
        payload = _payload(item.get("payload"), MAX_PAYLOAD)
        branch = UUID(str(item["branch_id"])) if item.get("branch_id") else None
        # Red team 06-12: the same operation pushed by two concurrent requests
        # (network retries) got two sequence numbers. One at a time per id.
        if conn.dialect.name == "postgresql":
            await conn.execute(text("SELECT pg_advisory_xact_lock(hashtextextended(:k, 6193))"),
                               {"k": f"relay-op:{op_id}"})
        # A retry: still waiting (any account: refused if not this one), or
        # already delivered (this account) — one look instead of two.
        seen = (await conn.execute(text(
            "SELECT seq, organization_id, 0 AS src FROM business_relay_ops WHERE id = :id"
            + (" UNION ALL SELECT seq, organization_id, 1 FROM business_relay_delivered"
               " WHERE id = :id AND organization_id = :org" if await _delivered_table(conn) else "")
            + " ORDER BY src LIMIT 1"), {"id": op_id, "org": org})).first()
        if seen is not None:
            if seen.organization_id != org:
                raise RelayAccessDenied
            result.append({"id": str(op_id), "seq": seen.seq})
            continue
        if not await _can_use(conn, org, user, branch, access):
            raise RelayRevoked
        seq = await _next_seq(conn, org)
        audience = await _destinations(conn, org, branch, source["id"], access)
        await conn.execute(insert(ops).values(
            id=op_id, organization_id=org, branch_id=branch, seq=seq, kind=kind,
            replica_id=source["id"], actor_user_id=user, payload=payload,
            created_us=stamp,
        ))
        if audience:
            await conn.execute(insert(inbox), [
                {"op_id": op_id, "replica_id": r} for r in audience])
        else:
            await _forget(conn, org, op_id, seq)
        result.append({"id": str(op_id), "seq": seq})
    # «Last seen» is kept to the minute, as on pull.
    if stamp - (source["last_seen_us"] or 0) >= SEEN_EVERY_US:
        await conn.execute(update(replicas).where(replicas.c.id == source["id"])
                           .values(last_seen_us=stamp))
    return result


def _payload(value, limit: int) -> bytes:
    if isinstance(value, (dict, list)):
        data = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()
    elif isinstance(value, str):
        try:
            data = base64.b64decode(value, validate=True)
        except ValueError as exc:
            raise RelayInvalid("Invalid payload") from exc
    else:
        raise RelayInvalid("Invalid payload")
    if not data or len(data) > limit:
        raise RelayInvalid("Invalid payload size")
    return data


async def _delivered_table(conn: AsyncConnection) -> bool:
    return await _table_exists(conn, "business_relay_delivered")


async def _forget(conn: AsyncConnection, org: UUID, op_id: UUID,
                  seq: int | None) -> None:
    """Drop the payload. Only the (id, seq) pair is kept, so a late retry of an
    already delivered push is answered with its original order, not
    re-sequenced. It holds no Business data."""
    if seq is not None and await _delivered_table(conn):
        await conn.execute(text("""
            INSERT INTO business_relay_delivered (id, organization_id, seq, created_us)
            VALUES (:id, :org, :seq, :at) ON CONFLICT (id) DO NOTHING
        """), {"id": op_id, "org": org, "seq": seq, "at": _now_us()})
    await conn.execute(delete(inbox).where(inbox.c.op_id == op_id))
    await conn.execute(delete(ops).where(ops.c.id == op_id))


async def pull(conn: AsyncConnection, *, org: UUID, user: UUID,
               replica_id: UUID, limit: int = MAX_BATCH,
               now: datetime | None = None) -> dict:
    source = await _replica(conn, org, user, replica_id)
    rows = (await conn.execute(
        select(ops).join(inbox, inbox.c.op_id == ops.c.id).where(
            inbox.c.replica_id == source["id"],
            ops.c.organization_id == org,
        ).order_by(ops.c.seq.is_(None).desc(), ops.c.seq, ops.c.created_us)
        .limit(max(1, min(limit, MAX_BATCH)))
    )).mappings().all()
    # A short page is the whole inbox: no count needed (most pulls).
    remaining = len(rows) if len(rows) < max(1, min(limit, MAX_BATCH)) else (await conn.scalar(
        select(func.count()).select_from(inbox)
        .where(inbox.c.replica_id == source["id"])) or 0)
    head = await conn.scalar(select(heads.c.last_seq)
                             .where(heads.c.organization_id == org)) or 0
    # «Last seen» is kept to the minute: no write on every idle look.
    stamp = _now_us(now)
    if stamp - (source["last_seen_us"] or 0) >= SEEN_EVERY_US:
        await conn.execute(update(replicas).where(replicas.c.id == source["id"])
                           .values(last_seen_us=stamp))
    return {
        "items": [{
            "id": str(r["id"]), "seq": r["seq"], "kind": r["kind"],
            "branch_id": str(r["branch_id"]) if r["branch_id"] else None,
            "replica_id": str(r["replica_id"]),
            "actor_user_id": str(r["actor_user_id"]),
            "payload": base64.b64encode(r["payload"]).decode(),
        } for r in rows],
        "drained": remaining <= len(rows),
        "head": head,
        "resync_required": source["resync_required"],
    }


async def ack(conn: AsyncConnection, *, org: UUID, user: UUID,
              replica_id: UUID, op_ids: Iterable[UUID]) -> int:
    source = await _replica(conn, org, user, replica_id)
    purged = 0
    # Same order in every transaction: no deadlock between two devices.
    for op_id in sorted({UUID(str(i)) for i in op_ids}, key=str):
        await conn.execute(delete(inbox).where(
            inbox.c.op_id == op_id, inbox.c.replica_id == source["id"]))
        if await _forget_if_delivered(conn, org, op_id):
            purged += 1
    return purged


async def _owner_side(conn: AsyncConnection, org: UUID, user: UUID) -> bool:
    """The organization's own accounts (not employees joined from their own
    accounts through branch membership)."""
    return bool(await conn.scalar(text("""
        SELECT 1 FROM public.users
        WHERE id = :user AND organization_id = :org AND status = 'active'
    """), {"user": user, "org": org}))


async def _may_serve(conn: AsyncConnection, org: UUID, server_user: UUID,
                     target_user: UUID) -> bool:
    """Security round 06-12: a full copy is trusted data for the device that
    receives it. Only the owner side serves copies — or a user's own other
    device. An employee's copy (their branches only, and possibly from a
    modified app) never becomes another account's data."""
    return server_user == target_user or await _owner_side(conn, org, server_user)


async def request_snapshot(conn: AsyncConnection, *, org: UUID, user: UUID,
                           replica_id: UUID, now: datetime | None = None) -> dict:
    """Ask the organization's other live replicas that may serve this one
    (see _may_serve) for a full copy. Whoever answers first serves it; the
    request itself is a control message."""
    source = await _replica(conn, org, user, replica_id)
    candidates = await _destinations(conn, org, None, source["id"])
    owners = dict((await conn.execute(select(replicas.c.id, replicas.c.user_id).where(
        replicas.c.id.in_(candidates)))).all()) if candidates else {}
    audience = [r for r in candidates
                if await _may_serve(conn, org, owners[r], user)]
    if not audience:
        # Nobody else holds data: this replica is the only copy.
        await conn.execute(update(replicas).where(replicas.c.id == source["id"])
                           .values(resync_required=False))
        return {"requested": False, "resync_required": False}
    # Already asked and nobody has answered yet: one waiting request is
    # enough (owner 09-12: a phone waiting for its copy asked again after
    # every sync — hundreds of rows for devices that never came back).
    asked = set((await conn.execute(
        select(inbox.c.replica_id).join(ops, ops.c.id == inbox.c.op_id)
        .where(ops.c.organization_id == org, ops.c.kind == "snapshot_request",
               ops.c.replica_id == source["id"],
               inbox.c.replica_id.in_(audience)))).scalars().all())
    # A device that appeared since then is asked too.
    audience = [r for r in audience if r not in asked]
    if not audience:
        return {"requested": True, "resync_required": True}
    from uuid import uuid4
    op_id = uuid4()
    # An employee's copy holds only the branches they may work in.
    own = await conn.scalar(text("""
        SELECT 1 FROM public.users WHERE id = :user AND organization_id = :org
    """), {"user": user, "org": org})
    branches = None
    if not own and await _has_members(conn):
        row = (await conn.execute(text("""
            SELECT branch_ids, all_branches FROM public.branch_members
            WHERE user_id = :user AND organization_id = :org AND status = 'active'
        """), {"user": user, "org": org})).first()
        if row is not None and not row.all_branches:
            try:
                branches = [str(b) for b in json.loads(row.branch_ids or "[]")]
            except ValueError:
                branches = []
    await conn.execute(insert(ops).values(
        id=op_id, organization_id=org, branch_id=None, seq=None,
        kind="snapshot_request", replica_id=source["id"], actor_user_id=user,
        payload=json.dumps({"replica_id": str(source["id"]),
                            "branch_ids": branches}).encode(),
        created_us=_now_us(now),
    ))
    await conn.execute(insert(inbox), [
        {"op_id": op_id, "replica_id": r} for r in audience])
    return {"requested": True, "resync_required": True}


async def branches_granted(conn: AsyncConnection, *, org: UUID, user: UUID,
                           branches: set[str] | None,
                           now: datetime | None = None) -> dict:
    """An employee was given branches (again). Whatever was recorded there
    while they had no access never reached their devices (owner 09-12: stock
    974 on the merchant's phone, 980 on the employee's — four sales made
    between taking a branch away and giving it back).

    1. Every operation of those branches the server still holds is queued
       for their devices again: a device stores an operation once (by id),
       so only the missed ones are applied, in their original order.
    2. What the server no longer holds comes as a full copy from a live
       owner-side device that is itself complete. A device still waiting
       for its own copy is never the source.

    ``branches`` None: every branch."""
    targets = (await conn.execute(select(replicas.c.id).where(
        replicas.c.organization_id == org, replicas.c.user_id == user,
        replicas.c.retired.is_(False)).with_for_update())).scalars().all()
    if not targets:
        return {"replicas": 0, "queued": 0, "resync": False}
    wanted = [ops.c.organization_id == org, ops.c.kind == "ops",
              ops.c.seq.is_not(None)]
    if branches is not None:
        ids = []
        for b in branches:
            try:
                ids.append(UUID(str(b)))
            except ValueError:
                continue
        if not ids:
            return {"replicas": len(targets), "queued": 0, "resync": False}
        wanted.append(ops.c.branch_id.in_(ids))
    queued = 0
    for rid in targets:
        missing = (await conn.execute(select(ops.c.id).where(
            *wanted, ops.c.replica_id != rid,
            ~select(inbox.c.op_id).where(inbox.c.op_id == ops.c.id,
                                         inbox.c.replica_id == rid).exists(),
        ))).scalars().all()
        if missing:
            await conn.execute(insert(inbox), [
                {"op_id": op_id, "replica_id": rid} for op_id in missing])
            queued += len(missing)
    alive = _now_us(now) - 3 * 86400 * 1_000_000
    sources = (await conn.execute(select(replicas.c.user_id).where(
        replicas.c.organization_id == org, replicas.c.retired.is_(False),
        replicas.c.resync_required.is_(False), replicas.c.user_id != user,
        replicas.c.last_seen_us >= alive).distinct())).scalars().all()
    resync = False
    for owner in sources:
        if await _owner_side(conn, org, owner):
            resync = True
            break
    if resync:
        await conn.execute(update(replicas).where(replicas.c.id.in_(targets))
                           .values(resync_required=True))
    return {"replicas": len(targets), "queued": queued, "resync": resync}


LIVE = timedelta(days=3)


async def _complete_source_lives(conn: AsyncConnection, org: UUID, target_user: UUID, *,
                                 exclude: set, now: datetime | None = None) -> bool:
    """Whether a device that holds a complete copy, may serve this account
    and was seen lately exists (other than ``exclude``)."""
    alive = _now_us(now) - int(LIVE.total_seconds()) * 1_000_000
    rows = (await conn.execute(select(replicas.c.id, replicas.c.user_id).where(
        replicas.c.organization_id == org, replicas.c.retired.is_(False),
        replicas.c.resync_required.is_(False),
        replicas.c.last_seen_us >= alive))).all()
    for rid, uid in rows:
        if rid not in exclude and await _may_serve(conn, org, uid, target_user):
            return True
    return False


async def serve_snapshot(conn: AsyncConnection, *, org: UUID, user: UUID,
                         replica_id: UUID, target: UUID, payload,
                         now: datetime | None = None) -> bool:
    """A live replica hands its full copy to one waiting replica."""
    source = await _replica(conn, org, user, replica_id)
    waiting = (await conn.execute(select(replicas).where(
        replicas.c.id == target, replicas.c.organization_id == org,
        replicas.c.retired.is_(False), replicas.c.resync_required.is_(True),
    ))).mappings().one_or_none()
    if waiting is None:
        return False
    if not await _may_serve(conn, org, user, waiting["user_id"]):
        raise RelayAccessDenied
    # A device still waiting for its own full copy holds an incomplete one:
    # it is never handed on as somebody else's data (owner 09-12) — while a
    # complete live device exists. When none does (the account's earlier
    # installs were removed and never come back), it is the best copy there
    # is, and a new device must not wait for ever.
    if source["resync_required"] and await _complete_source_lives(
            conn, org, waiting["user_id"], exclude={source["id"], target}, now=now):
        return False
    # One snapshot per waiting replica: a second answer is not needed.
    pending = await conn.scalar(
        select(func.count()).select_from(ops).join(inbox, inbox.c.op_id == ops.c.id)
        .where(ops.c.kind == "snapshot", inbox.c.replica_id == target))
    if pending:
        return False
    from uuid import uuid4
    op_id = uuid4()
    await conn.execute(insert(ops).values(
        id=op_id, organization_id=org, branch_id=None, seq=None,
        kind="snapshot", replica_id=source["id"], actor_user_id=user,
        payload=_payload(payload, MAX_SNAPSHOT), created_us=_now_us(now),
    ))
    await conn.execute(insert(inbox).values(op_id=op_id, replica_id=target))
    # What the serving device itself has not received yet is not inside its
    # copy — and was sequenced before the waiting device could be among its
    # destinations if that one registered later. It follows the copy now
    # (stored once by id; only the branches the waiting account works in).
    behind = (await conn.execute(
        select(ops.c.id, ops.c.branch_id).join(inbox, inbox.c.op_id == ops.c.id).where(
            inbox.c.replica_id == source["id"], ops.c.organization_id == org,
            ops.c.kind == "ops", ops.c.seq.is_not(None), ops.c.replica_id != target,
        ).order_by(ops.c.seq))).all()
    have = set((await conn.execute(select(inbox.c.op_id).where(
        inbox.c.replica_id == target))).scalars().all()) if behind else set()
    behind = [(oid, branch) for oid, branch in behind if oid not in have]
    access: dict = {}
    follow = [{"op_id": oid, "replica_id": target} for oid, branch in behind
              if await _can_use(conn, org, waiting["user_id"], branch, access)]
    if follow:
        await conn.execute(insert(inbox), follow)
    return True


async def snapshot_applied(conn: AsyncConnection, *, org: UUID, user: UUID,
                           replica_id: UUID) -> None:
    source = await _replica(conn, org, user, replica_id, lock=True)
    await conn.execute(update(replicas).where(replicas.c.id == source["id"])
                       .values(resync_required=False))


async def my_replicas(conn: AsyncConnection, *, org: UUID,
                      user: UUID) -> list[dict]:
    """The caller's own live devices (for device management)."""
    rows = (await conn.execute(select(replicas).where(
        replicas.c.organization_id == org, replicas.c.user_id == user,
        replicas.c.retired.is_(False),
    ).order_by(replicas.c.created_us))).mappings().all()
    return [{"replica_id": str(r["id"]), "created_us": r["created_us"],
             "last_seen_us": r["last_seen_us"],
             "session_id": str(r["session_id"]) if r["session_id"] else None}
            for r in rows]


async def retire(conn: AsyncConnection, *, org: UUID, user: UUID,
                 replica_id: UUID) -> None:
    """A device leaves (logout, uninstall, test device): nothing waits for it
    any more, and what only waited for it is deleted."""
    source = await _replica(conn, org, user, replica_id, lock=True)
    await _retire(conn, org, source["id"])


async def retire_sessions(conn: AsyncConnection, *, org: UUID) -> int:
    """A replica whose last session was revoked (logout, removed device) stops
    receiving; what waited for it is dropped."""
    rows = (await conn.execute(text("""
        SELECT r.id FROM business_relay_replicas r
        JOIN public.user_sessions s ON s.id = r.session_id
        WHERE r.organization_id = :org AND NOT r.retired AND NOT s.is_active
    """), {"org": org})).scalars().all()
    for rid in rows:
        await _retire(conn, org, rid)
    return len(rows)


async def _retire(conn: AsyncConnection, org: UUID, rid: UUID) -> None:
    await conn.execute(update(replicas).where(replicas.c.id == rid)
                       .values(retired=True))
    waiting = (await conn.execute(select(inbox.c.op_id)
                                  .where(inbox.c.replica_id == rid))).scalars().all()
    await conn.execute(delete(inbox).where(inbox.c.replica_id == rid))
    for op_id in sorted(set(waiting), key=str):
        await _forget_if_delivered(conn, org, op_id)


async def reset_organization(conn: AsyncConnection, *, org: UUID, user: UUID,
                             replica_id: UUID | None,
                             now: datetime | None = None,
                             event: dict | None = None) -> int:
    """The owner reset the whole Business account. Every operation still on
    its way is dropped (it would bring the old data back), and every other
    device of the organization — the owner's other phones and every
    employee's copy of this workspace — receives one «reset» message telling
    it to empty its copy. Personal data is never part of this relay.

    The relay keeps nothing of the account: the message carries only the
    time of the reset. Returns how many devices were told."""
    waiting = select(ops.c.id).where(ops.c.organization_id == org)
    await conn.execute(delete(inbox).where(inbox.c.op_id.in_(waiting)))
    await conn.execute(delete(ops).where(ops.c.organization_id == org))
    targets = (await conn.execute(select(replicas.c.id).where(
        replicas.c.organization_id == org,
        replicas.c.retired.is_(False),
        *([replicas.c.id != replica_id] if replica_id is not None else []),
    ))).scalars().all()
    if not targets:
        return 0
    at = _now_us(now)
    message = uuid4()
    await conn.execute(insert(ops).values(
        id=message, organization_id=org, branch_id=None, seq=None, kind="reset",
        replica_id=replica_id or message, actor_user_id=user,
        # Which device reset (its name/model only), so the others can say so.
        payload=json.dumps({"reset_us": at, **({"reset": event} if event else {})}).encode(),
        created_us=at,
    ))
    await conn.execute(insert(inbox), [{"op_id": message, "replica_id": rid} for rid in targets])
    # They start again from nothing: no copy to ask for.
    await conn.execute(update(replicas).where(replicas.c.id.in_(targets))
                       .values(resync_required=False))
    return len(targets)


async def purge_expired(conn: AsyncConnection, *, now: datetime | None = None,
                        retention: timedelta = RETENTION) -> int:
    """Nothing waits on the server longer than the retention. A replica that
    misses an operation this way must take a snapshot when it returns."""
    cutoff = _now_us((now or datetime.now(timezone.utc)) - retention)
    expired = (await conn.execute(select(ops.c.id, ops.c.organization_id, ops.c.seq)
                                  .where(ops.c.created_us < cutoff))).all()
    for op_id, org, seq in expired:
        missed = (await conn.execute(select(inbox.c.replica_id)
                                     .where(inbox.c.op_id == op_id))).scalars().all()
        if missed:
            await conn.execute(update(replicas).where(replicas.c.id.in_(missed))
                               .values(resync_required=True))
        await _forget(conn, org, op_id, seq)
    # Delivered to every device but left behind by the old acknowledgement
    # race: nothing waits for it, so it goes now (an hour's margin).
    settled = _now_us(now) - 3600 * 1_000_000
    done = (await conn.execute(select(ops.c.id, ops.c.organization_id).where(
        ops.c.kind == "ops", ops.c.seq.is_not(None), ops.c.created_us < settled,
        ~select(inbox.c.op_id).where(inbox.c.op_id == ops.c.id).exists(),
    ).limit(5000))).all()
    for op_id, org in done:
        await _forget_if_delivered(conn, org, op_id)
    if await _delivered_table(conn):
        await conn.execute(text(
            "DELETE FROM business_relay_delivered WHERE created_us < :cutoff"
        ), {"cutoff": cutoff})
    return len(expired) + len(done)


DELIVERED_DDL = """
CREATE TABLE IF NOT EXISTS business_relay_delivered (
  id UUID PRIMARY KEY,
  organization_id UUID NOT NULL,
  seq BIGINT NOT NULL,
  created_us BIGINT NOT NULL
)
"""


async def install(conn: AsyncConnection) -> None:
    await conn.run_sync(metadata.create_all)
    await conn.execute(text(DELIVERED_DDL))
    # Production readiness (10-12): the periodic purge of this list read the
    # whole table every time (one row per delivered operation, 90 days).
    await conn.execute(text(
        "CREATE INDEX IF NOT EXISTS business_relay_delivered_created "
        "ON business_relay_delivered (created_us)"))
