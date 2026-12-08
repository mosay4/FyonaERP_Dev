"""Temporary write freeze and permanent retirement of this server.

Used by the Recovery Center of FYONA Control (prompt 10, 08-12):

* **freeze** — before the final backup ahead of a switch to a standby server,
  every write is refused for a few minutes so nothing lands between that
  backup and the switch. It always ends by itself after ``max_minutes``.
* **retired** — after the switch, the OLD server must never take a write
  again (two servers writing = split brain). It stays until explicitly
  lifted.

A refused write is answered exactly like an unreachable server: ``503`` with a
plain-text body and ``Retry-After``. The apps already treat that as being
offline: the operation stays in the device queue and is sent again silently
(lib/core/network/api_client.dart ``gatewayDownAsOffline``). Nothing new is
shown to users.

The state is one small JSON file (all workers of this host read it, it
survives restarts): ``FYONA_WRITE_FREEZE_FILE``, else the service's
``$STATE_DIRECTORY/write-freeze.json``.
"""
from __future__ import annotations

import json
import os
import tempfile
import time
from typing import Optional

from starlette.responses import PlainTextResponse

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


def _path() -> str:
    explicit = os.environ.get("FYONA_WRITE_FREEZE_FILE")
    if explicit:
        return explicit
    state = os.environ.get("STATE_DIRECTORY", "").split(":")[0]
    base = state or os.path.join(tempfile.gettempdir(), "fyona")
    return os.path.join(base, "write-freeze.json")


_cache: tuple[float, Optional[dict]] = (-1.0, None)


def state(now: Optional[float] = None) -> dict:
    """{"frozen", "retired", "since", "until"} as it applies now."""
    global _cache
    now = time.time() if now is None else now
    path = _path()
    try:
        mtime = os.stat(path).st_mtime
    except OSError:
        return {"frozen": False, "retired": False, "since": None, "until": None}
    if _cache[0] != mtime:
        try:
            with open(path, encoding="utf-8") as f:
                raw = json.load(f)
        except (OSError, ValueError):
            raw = None
        _cache = (mtime, raw if isinstance(raw, dict) else None)
    raw = _cache[1] or {}
    retired = raw.get("retired") is True
    until = raw.get("until")
    frozen = retired or (raw.get("frozen") is True and isinstance(until, (int, float)) and until > now)
    return {
        "frozen": frozen,
        "retired": retired,
        "since": raw.get("since") if frozen else None,
        "until": None if retired or not frozen else until,
    }


def set_state(*, frozen: bool, max_minutes: float = 15, retired: Optional[bool] = None,
              now: Optional[float] = None) -> dict:
    now = time.time() if now is None else now
    current = state(now)
    keep_retired = current["retired"] if retired is None else retired
    minutes = max(1.0, min(float(max_minutes or 15), MAX_MINUTES))
    record = {
        "frozen": bool(frozen or keep_retired),
        "retired": bool(keep_retired),
        "since": (current["since"] or now) if (frozen or keep_retired) else None,
        "until": None if keep_retired or not frozen else now + minutes * 60,
    }
    path = _path()
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".write-freeze.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(record, f)
    os.replace(tmp, path)
    return state(now)


def refuses(method: str, path: str, now: Optional[float] = None) -> bool:
    if method.upper() not in _WRITE_METHODS:
        return False
    if path.startswith(_OPEN_PREFIXES):
        return False
    return state(now)["frozen"]


async def guard(request, call_next):
    if refuses(request.method, request.url.path):
        # Plain text on purpose: the apps read a 503 without a JSON body as
        # «server unreachable» and keep the work queued.
        return PlainTextResponse("temporarily unavailable", status_code=503,
                                 headers={"Retry-After": "60", "Cache-Control": "no-store"})
    return await call_next(request)
