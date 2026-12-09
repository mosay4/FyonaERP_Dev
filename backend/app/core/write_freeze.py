"""Temporary write freeze, switchover hold and permanent retirement.

Used by the Recovery Center of FYONA Control (prompt 10, 08-12; 08-12g):

* **freeze** — a short maintenance pause. Ends by itself after
  ``max_minutes`` (at most an hour).
* **hold** — the freeze of a SWITCH between servers. It never ends by
  itself: not when a timer runs out, not after a restart. Only an explicit
  ``{"frozen": false, "hold": false}`` lifts it (cancel on the old server,
  open on the new one).
* **retired** — after the switch the OLD server never takes a write again.
  Only an explicit rollback (``"retired": false``) lifts it.

Two servers must never accept writes together, so a server that comes up on
a database restored from another server stays on hold: the database records
which server owns it (``app_config`` key ``write_freeze.owner``) and this
server's identity lives outside the backup (``<state dir>/instance-id`` plus
``/etc/machine-id``). Opening such a server needs proof that the old one is
isolated: the instance id the OLD server reports as retired, which must be
the owner recorded in the restored database — or, when the old server is
gone for good, the owner's explicit ``old_server_gone`` confirmation.

A refused write is answered exactly like an unreachable server: ``503`` with a
plain-text body and ``Retry-After``. The apps already treat that as being
offline: the operation stays in the device queue and is sent again silently
(lib/core/network/api_client.dart ``gatewayDownAsOffline``). Nothing new is
shown to users.

The state is one small JSON file (all workers of this host read it, it
survives restarts): ``FYONA_WRITE_FREEZE_FILE``, else the service's
``$STATE_DIRECTORY/write-freeze.json``. A file that exists but cannot be read
counts as a hold (closed, never open by accident).
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import tempfile
import time
import uuid
from typing import Optional

from starlette.responses import PlainTextResponse

logger = logging.getLogger(__name__)

_WRITE_METHODS = {"POST", "PUT", "PATCH", "DELETE"}

# Always open: the admin (to lift the freeze), sign-in, health and metrics.
_OPEN_PREFIXES = (
    "/api/v1/admin/",
    "/fyona-admin",
    "/api/v1/auth",
    "/api/v1/health",
    "/health",
    "/metrics",
)

MAX_MINUTES = 60
OWNER_KEY = "write_freeze.owner"


class OpenRefused(Exception):
    """Opening a restored server without proof that the old one is isolated."""


def _path() -> str:
    explicit = os.environ.get("FYONA_WRITE_FREEZE_FILE")
    if explicit:
        return explicit
    state = os.environ.get("STATE_DIRECTORY", "").split(":")[0]
    base = state or os.path.join(tempfile.gettempdir(), "fyona")
    return os.path.join(base, "write-freeze.json")


_cache: tuple[float, object] = (-1.0, None)
_UNREADABLE = object()


def _read_raw():
    """None (no file), a dict, or _UNREADABLE."""
    global _cache
    path = _path()
    try:
        mtime = os.stat(path).st_mtime
    except FileNotFoundError:
        return None
    except OSError:
        return _UNREADABLE
    if _cache[0] != mtime:
        try:
            with open(path, encoding="utf-8") as f:
                raw = json.load(f)
        except (OSError, ValueError):
            raw = _UNREADABLE
        _cache = (mtime, raw if isinstance(raw, dict) else _UNREADABLE)
    return _cache[1]


def state(now: Optional[float] = None) -> dict:
    """{"frozen", "hold", "retired", "since", "until", "reason"} as it applies now."""
    now = time.time() if now is None else now
    raw = _read_raw()
    if raw is None:
        raw = {}
    elif raw is _UNREADABLE:
        raw = {"hold": True, "frozen": True, "reason": "unreadable"}
    retired = raw.get("retired") is True
    hold = raw.get("hold") is True
    until = raw.get("until")
    frozen = retired or hold or (
        raw.get("frozen") is True and isinstance(until, (int, float)) and until > now)
    return {
        "frozen": frozen,
        "hold": hold and not retired,
        "retired": retired,
        "since": raw.get("since") if frozen else None,
        "until": None if (retired or hold or not frozen) else until,
        "reason": raw.get("reason") if frozen else None,
    }


def _write(record: dict) -> None:
    global _cache
    path = _path()
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".write-freeze.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(record, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    _cache = (-1.0, None)


def set_state(*, frozen: bool, max_minutes: float = 15, retired: Optional[bool] = None,
              hold: Optional[bool] = None, reason: Optional[str] = None,
              now: Optional[float] = None) -> dict:
    """Retired and hold are sticky: a plain ``frozen: false`` (or a timer)
    lifts neither. Only ``retired=False`` / ``hold=False`` do."""
    now = time.time() if now is None else now
    current = state(now)
    keep_retired = current["retired"] if retired is None else bool(retired)
    keep_hold = current["hold"] if hold is None else bool(hold)
    if keep_retired:
        keep_hold = False  # retirement supersedes the switch hold
    closed = bool(frozen or keep_retired or keep_hold)
    minutes = max(1.0, min(float(max_minutes or 15), MAX_MINUTES))
    if not closed:
        why = None
    elif reason:
        why = reason
    elif keep_retired:
        why = "retired"
    elif keep_hold:
        why = current["reason"] if current["hold"] and current["reason"] else "switch"
    else:
        why = "maintenance"
    record = {
        "frozen": closed,
        "retired": keep_retired,
        "hold": keep_hold,
        "since": (current["since"] or now) if closed else None,
        "until": None if (keep_retired or keep_hold or not frozen) else now + minutes * 60,
        "reason": why,
    }
    _write(record)
    return state(now)


# ── identity of this server (never part of a backup) ─────────────────────────
def instance_id() -> str:
    base = os.path.dirname(_path())
    local = os.path.join(base, "instance-id")
    try:
        with open(local, encoding="utf-8") as f:
            mine = f.read().strip()
    except FileNotFoundError:
        mine = ""
    if not mine:
        os.makedirs(base, mode=0o700, exist_ok=True)
        mine = uuid.uuid4().hex
        fd, tmp = tempfile.mkstemp(dir=base, prefix=".instance-id.")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(mine)
        try:
            os.link(tmp, local)  # first writer wins (several workers start together)
        except FileExistsError:
            pass
        finally:
            os.unlink(tmp)
        with open(local, encoding="utf-8") as f:
            mine = f.read().strip()
    machine = ""
    for p in (os.environ.get("FYONA_MACHINE_ID_FILE") or "/etc/machine-id",):
        try:
            with open(p, encoding="utf-8") as f:
                machine = f.read().strip()
        except OSError:
            pass
    return hashlib.sha256(f"{machine}:{mine}".encode()).hexdigest()[:24]


# ── ownership recorded in the database ──────────────────────────────────────
_verified = False
task = None  # the start-up check (kept referenced)


def _owner_check_required() -> bool:
    """Server deployments (systemd gives STATE_DIRECTORY). Off in unit tests
    that build the app without a state directory."""
    if os.environ.get("FYONA_WRITE_FREEZE_OWNER_CHECK") == "0":
        return False
    return bool(os.environ.get("STATE_DIRECTORY") or os.environ.get("FYONA_WRITE_FREEZE_OWNER_CHECK") == "1")


async def _read_owner(session) -> Optional[dict]:
    from sqlalchemy import select
    from app.core.security import decrypt_secret
    from app.domain.entities.payment_entities import AppSetting

    row = (await session.execute(select(AppSetting).where(AppSetting.key == OWNER_KEY))).scalar_one_or_none()
    if row is None:
        return None
    value = json.loads(decrypt_secret(row.value_encrypted))  # unreadable → raises → stays closed
    if not isinstance(value, dict) or not value.get("owner"):
        raise ValueError("bad owner record")
    return value


async def _write_owner(session, value: dict) -> None:
    from sqlalchemy import select
    from app.core.security import encrypt_secret
    from app.domain.entities.payment_entities import AppSetting

    raw = encrypt_secret(json.dumps(value))
    row = (await session.execute(select(AppSetting).where(AppSetting.key == OWNER_KEY)
                                 .with_for_update())).scalar_one_or_none()
    if row is None:
        session.add(AppSetting(key=OWNER_KEY, value_encrypted=raw))
    else:
        row.value_encrypted = raw
    await session.commit()


async def verify_ownership(session) -> dict:
    """At start-up (and until it succeeds): is this database ours?

    * no record yet (first start after this feature) → claim it;
    * recorded owner is this server → re-assert a retirement recorded there
      (a lost state file must not reopen a retired server);
    * another owner → the database was restored here from another server:
      hold until the Recovery Center opens it with proof.
    """
    global _verified
    me = instance_id()
    record = await _read_owner(session)
    if record is None:
        await _write_owner(session, {"owner": me, "retired": []})
        outcome = "claimed"
    elif record["owner"] == me:
        if me in (record.get("retired") or []) and not state()["retired"]:
            set_state(frozen=True, retired=True)
            outcome = "retired"
        else:
            outcome = "owner"
    else:
        if not state()["frozen"] or not (state()["hold"] or state()["retired"]):
            set_state(frozen=True, hold=True, reason="restored")
        outcome = "restored"
    _verified = True
    return {"outcome": outcome, "instance": me, "owner": (record or {}).get("owner", me)}


async def ownership_loop(session_factory) -> None:
    """Retries until the check succeeded once; writes stay closed meanwhile.

    Only where the state survives restarts (a service state folder): with a
    throw-away location the identity would change on every start and the
    server would wrongly take itself for a restored copy."""
    global _verified
    if not _owner_check_required():
        _verified = True
        return
    delay = 2.0
    while not _verified:
        try:
            async with session_factory() as session:
                result = await verify_ownership(session)
            logger.warning("write_freeze_ownership %s", result)
            return
        except Exception as exc:  # DB not up yet, unreadable record…
            logger.warning("write_freeze_ownership_pending %s", exc)
            await asyncio.sleep(delay)
            delay = min(delay * 2, 30.0)


async def describe(session) -> dict:
    out = dict(state())
    out["instance"] = instance_id()
    try:
        record = await _read_owner(session)
        out["owner"] = (record or {}).get("owner")
        out["retired_instances"] = (record or {}).get("retired") or []
    except Exception:
        out["owner"] = None
    out["verified"] = _verified or not _owner_check_required()
    return out


async def change(session, *, frozen: bool, max_minutes: float = 15,
                 retired: Optional[bool] = None, hold: Optional[bool] = None,
                 retired_instance: Optional[str] = None, old_server_gone: bool = False) -> dict:
    """The admin endpoint. Opening (``hold=False``) a server whose database
    belongs to another server needs proof that the old one is isolated."""
    global _verified
    me = instance_id()
    record = await _read_owner(session)
    if hold is False:
        owner = (record or {}).get("owner", me)
        if owner != me:
            proven = retired_instance is not None and retired_instance == owner
            if not (proven or old_server_gone):
                raise OpenRefused(owner)
            # This server now owns the database: a restart keeps it open.
            await _write_owner(session, {"owner": me, "retired": list((record or {}).get("retired") or [])
                                         + ([owner] if owner not in ((record or {}).get("retired") or []) else [])})
            record = await _read_owner(session)
        _verified = True
    if retired is not None and record is not None and record.get("owner") == me:
        listed = [x for x in (record.get("retired") or []) if x != me]
        if retired:
            listed.append(me)
        await _write_owner(session, {"owner": me, "retired": listed})
    result = set_state(frozen=frozen, max_minutes=max_minutes, retired=retired, hold=hold)
    result["instance"] = me
    return result


def refuses(method: str, path: str, now: Optional[float] = None) -> bool:
    if method.upper() not in _WRITE_METHODS:
        return False
    if path.startswith(_OPEN_PREFIXES):
        return False
    if not _verified and _owner_check_required():
        return True  # who owns this database is not known yet
    return state(now)["frozen"]


async def guard(request, call_next):
    if refuses(request.method, request.url.path):
        # Plain text on purpose: the apps read a 503 without a JSON body as
        # «server unreachable» and keep the work queued.
        return PlainTextResponse("temporarily unavailable", status_code=503,
                                 headers={"Retry-After": "60", "Cache-Control": "no-store"})
    return await call_next(request)
