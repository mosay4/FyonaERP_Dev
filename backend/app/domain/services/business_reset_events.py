"""The last whole-account Business reset of an organization (owner 06-12).

«أي جوال فاتح أي فرع ومشغل التطبيق يتم تحديث البيانات مباشره واظهار تنبيه
للاجهزه … ويذكر له تفاصيل الجهاز الآخر الذي قام بعملية التصفير».

Only the fact of the reset is kept — when, and which device of the owner did
it (name, model, system). Never any business data. With it:

* every branch token issued before the reset is refused with the code
  `business_reset` (whatever screen the other phone is on, its next request
  tells it), see `guard`;
* a device that has not taken the relay's «reset» message yet cannot send
  its old operations back (business_relay push);
* a reset may only be done by the primary device, or with a code from it or
  by WhatsApp: `issue_grant` / `check_grant`.
"""
from __future__ import annotations

import time
from datetime import datetime, timedelta, timezone
from typing import Optional
from uuid import UUID, uuid4

from app.core.jwt_compat import jwt
from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncSession

TABLE = "business_reset_events"

_DDL = f"""
CREATE TABLE IF NOT EXISTS {TABLE} (
  organization_id UUID PRIMARY KEY,
  reset_id UUID NOT NULL,
  reset_at TIMESTAMPTZ NOT NULL,
  actor_user_id UUID NOT NULL,
  device_id TEXT,
  device_name TEXT,
  device_model TEXT,
  device_os TEXT
)
"""

# Per process: org -> (event | None, read at). A reset in this process
# replaces its entry at once; other processes see it within the TTL.
_CACHE: dict[str, tuple[Optional[dict], float]] = {}
_TTL = 5.0
_installed = False

GRANT_TTL = timedelta(minutes=10)


def _id(db: AsyncSession, value):
    """A UUID for a raw query: PostgreSQL takes it as is, SQLite (tests) as text."""
    if value is None or db.bind.dialect.name == "postgresql":
        return value
    return str(value)


async def _install(db: AsyncSession) -> None:
    global _installed
    if not _installed:
        await db.execute(text(_DDL))
        _installed = True


def _view(row) -> dict:
    at = row.reset_at
    if isinstance(at, str):  # SQLite (tests) returns text
        at = datetime.fromisoformat(at)
        if at.tzinfo is None:
            at = at.replace(tzinfo=timezone.utc)
    return {
        "reset_id": str(row.reset_id),
        "at": at.isoformat() if at else None,
        "at_ts": at.timestamp() if at else None,
        "device_id": row.device_id,
        "device_name": row.device_name or "",
        "device_model": row.device_model or "",
        "device_os": row.device_os or "",
    }


async def record(db: AsyncSession, org: UUID, actor: UUID, device=None,
                 now: Optional[datetime] = None) -> dict:
    """Stores this reset (inside the reset's transaction)."""
    await _install(db)
    now = now or datetime.now(timezone.utc)
    rid = uuid4()
    params = {
        "o": _id(db, org), "r": _id(db, rid), "t": now, "u": _id(db, actor),
        "d": getattr(device, "device_id", None),
        "n": (getattr(device, "custom_name", None) or getattr(device, "name", None) or "")[:100] or None,
        "m": (getattr(device, "model", None) or "")[:100] or None,
        "s": " ".join(p for p in (getattr(device, "os", None), getattr(device, "os_version", None)) if p)[:60] or None,
    }
    await db.execute(text(f"""
        INSERT INTO {TABLE} (organization_id, reset_id, reset_at, actor_user_id,
                             device_id, device_name, device_model, device_os)
        VALUES (:o, :r, :t, :u, :d, :n, :m, :s)
        ON CONFLICT (organization_id) DO UPDATE SET
          reset_id = EXCLUDED.reset_id, reset_at = EXCLUDED.reset_at,
          actor_user_id = EXCLUDED.actor_user_id, device_id = EXCLUDED.device_id,
          device_name = EXCLUDED.device_name, device_model = EXCLUDED.device_model,
          device_os = EXCLUDED.device_os
    """), params)
    event = {
        "reset_id": str(rid), "at": now.isoformat(), "at_ts": now.timestamp(),
        "device_id": params["d"], "device_name": params["n"] or "",
        "device_model": params["m"] or "", "device_os": params["s"] or "",
    }
    _CACHE[str(org)] = (event, time.monotonic())
    return event


async def latest(db: AsyncSession, org: UUID | str) -> Optional[dict]:
    key = str(org)
    hit = _CACHE.get(key)
    if hit is not None and time.monotonic() - hit[1] < _TTL:
        return hit[0]
    # Read only: the table exists from the first reset on (no reset yet: none).
    if db.bind.dialect.name == "postgresql":
        exists = (await db.execute(text("SELECT to_regclass(:t)"), {"t": TABLE})).scalar()
    else:
        exists = (await db.execute(text(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = :t"),
            {"t": TABLE})).scalar()
    row = None if exists is None else (await db.execute(text(
        f"SELECT reset_id, reset_at, device_id, device_name, device_model, device_os "
        f"FROM {TABLE} WHERE organization_id = :o"), {"o": _id(db, UUID(key))})).first()
    event = _view(row) if row is not None else None
    _CACHE[key] = (event, time.monotonic())
    return event


def error_detail(event: dict) -> dict:
    """The `business_reset` error every refused request carries."""
    who = event.get("device_name") or event.get("device_model") or ""
    return {
        "code": "business_reset",
        "message_ar": f"تم تصفير حساب الأعمال من جهاز آخر{(' (' + who + ')') if who else ''}",
        "message_en": f"The Business account was reset on another device{(' (' + who + ')') if who else ''}",
        "reset": event,
    }


async def gone_branch_detail(db: AsyncSession, org: UUID, scope: dict) -> dict:
    """A branch token whose branch no longer exists (06-12: the merchant's
    phone kept the branch of before the reset and every search answered
    «الفرع غير موجود»). After a whole-account reset it is that reset —
    recorded, or (resets before the record existed) seen from the main
    branch made after the token — and the phone empties its copy; any
    other deleted branch is simply no longer selectable."""
    event = await latest(db, org)
    issued = scope.get("issued_at")
    if event is None:
        from sqlalchemy import select

        from app.domain.entities.sale_entities import Branch

        made = (await db.execute(select(Branch.created_at).where(
            Branch.organization_id == org, Branch.is_default.is_(True))
            .order_by(Branch.created_at.desc()).limit(1))).scalar_one_or_none()
        if made is not None and made.tzinfo is None:
            made = made.replace(tzinfo=timezone.utc)
        if made is not None and (issued is None or float(issued) < made.timestamp()):
            event = {"reset_id": "", "at": made.isoformat(), "at_ts": made.timestamp(),
                     "device_id": None, "device_name": "", "device_model": "", "device_os": ""}
    elif issued is not None and event.get("at_ts") and float(issued) >= float(event["at_ts"]):
        event = None
    if event is not None:
        return error_detail(event)
    return {"code": "branch_scope_denied",
            "message": "هذا الفرع لم يعد موجوداً، اختر فرعاً من القائمة"}


# ── The guard: branch tokens older than the reset are refused ──
_EXEMPT = (
    "/api/v1/auth", "/api/v1/auth2", "/api/v1/branches/select",
    "/api/v1/branches/reset-all", "/api/v1/push", "/api/v1/health",
    # The relay brings the «reset» message itself (and wipes the copy); its
    # push is refused while that message waits (api/v1/business_relay.py).
    "/api/v1/business-relay",
)


async def guard(request, call_next):
    token = request.headers.get("X-Branch-Token")
    path = request.url.path
    if token and path.startswith("/api/v1/") and not path.startswith(_EXEMPT):
        from app.domain.services.branch_service import decode_scope_token

        scope = decode_scope_token(token) or {}
        org = scope.get("org")
        issued = scope.get("issued_at")
        if org and issued is not None:
            hit = _CACHE.get(str(org))
            if hit is not None and time.monotonic() - hit[1] < _TTL:
                event = hit[0]
            else:
                try:
                    from app.core.database import async_session_factory

                    async with async_session_factory() as db:
                        event = await latest(db, org)
                except Exception:  # never let the check itself break a request
                    event = None
            if event and event.get("at_ts") and float(issued) < float(event["at_ts"]):
                from fastapi.responses import JSONResponse

                detail = error_detail(event)
                return JSONResponse(
                    {"success": False, "detail": detail, "message": detail["message_ar"]},
                    status_code=409)
    return await call_next(request)


# ── Who may reset: a short-lived grant after the device check ──
def issue_grant(user_id: UUID, device_id: str, mode: str) -> str:
    from app.core.config import settings

    now = datetime.now(timezone.utc)
    return jwt.encode({"typ": "business_reset_grant", "sub": str(user_id),
                       "dev": device_id, "mode": mode, "iat": now,
                       "exp": now + GRANT_TTL},
                      settings.JWT_SECRET_KEY, algorithm=settings.JWT_ALGORITHM)


def check_grant(grant: Optional[str], user_id: UUID) -> Optional[dict]:
    from app.core.config import settings

    if not grant:
        return None
    try:
        claims = jwt.decode(grant, settings.JWT_SECRET_KEY,
                            algorithms=[settings.JWT_ALGORITHM])
    except Exception:
        return None
    if claims.get("typ") != "business_reset_grant" or claims.get("sub") != str(user_id):
        return None
    return claims
