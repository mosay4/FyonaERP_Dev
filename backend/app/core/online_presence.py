"""Who is using the app right now (owner 10-12, capacity planning).

Every signed-in request marks its account as "seen" in this worker's memory —
no database work on the request path. Twice a minute each worker writes its
marks in ONE statement to `online_presence(user_id, last_seen)`. The admin's
monitoring probe then counts the accounts seen in the last five minutes: the
number of people connected at the same moment, across all workers.

Only the account id and a time are kept (no content, no device data), rows
older than two days are dropped. Counting never fails a request: every error
here is swallowed.
"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import random
import time
from datetime import datetime, timezone

from sqlalchemy import text
from starlette.types import ASGIApp, Receive, Scope, Send

logger = logging.getLogger(__name__)

FLUSH_SECONDS = 30
KEEP_DAYS = 2
_MAX_PENDING = 50_000           # memory bound if the database is away for long

_seen: dict[str, float] = {}
_ready = False
_last_prune = 0.0


def subject_of(authorization: str | None) -> str | None:
    """Account id inside a bearer token, read without checking the signature:
    the mark is only kept when the request itself was accepted (see Layer)."""
    if not authorization or not authorization[:7].lower() == "bearer ":
        return None
    parts = authorization[7:].strip().split(".")
    if len(parts) != 3:
        return None
    try:
        payload = parts[1] + "=" * (-len(parts[1]) % 4)
        sub = json.loads(base64.urlsafe_b64decode(payload)).get("sub")
    except Exception:  # noqa: BLE001
        return None
    sub = str(sub or "").strip()
    return sub[:80] if sub else None


def mark(sub: str, now: float | None = None) -> None:
    if len(_seen) < _MAX_PENDING or sub in _seen:
        _seen[sub] = now or time.time()


class Layer:
    """Pure ASGI: marks the account of every accepted signed-in request."""

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        sub = None
        try:
            for k, v in scope.get("headers") or ():
                if k == b"authorization":
                    sub = subject_of(v.decode("latin-1"))
                    break
        except Exception:  # noqa: BLE001
            sub = None
        if sub is None:
            await self.app(scope, receive, send)
            return

        async def send_wrapper(message):
            # a refused token (401/403) is not a connected user
            if message["type"] == "http.response.start" and message.get("status", 500) not in (401, 403):
                try:
                    mark(sub)
                except Exception:  # noqa: BLE001
                    pass
            await send(message)

        await self.app(scope, receive, send_wrapper)


async def flush(session_factory) -> int:
    """Write this worker's marks; returns how many accounts were written."""
    global _ready, _last_prune
    if not _seen:
        return 0
    batch = dict(_seen)
    _seen.clear()
    ids = sorted(batch)                       # same order in every worker: no lock cycles
    stamps = [datetime.fromtimestamp(batch[i], timezone.utc) for i in ids]
    try:
        async with session_factory() as s:
            if not _ready:
                await s.execute(text("SELECT pg_advisory_xact_lock(771020261210)"))
                await s.execute(text(
                    "CREATE TABLE IF NOT EXISTS online_presence (user_id text PRIMARY KEY, last_seen timestamptz NOT NULL)"))
                await s.execute(text("CREATE INDEX IF NOT EXISTS online_presence_last_seen ON online_presence (last_seen)"))
                await s.commit()
                _ready = True
            await s.execute(
                text("INSERT INTO online_presence (user_id, last_seen) "
                     "SELECT * FROM unnest(CAST(:ids AS text[]), CAST(:stamps AS timestamptz[])) "
                     "ON CONFLICT (user_id) DO UPDATE SET last_seen = GREATEST(online_presence.last_seen, EXCLUDED.last_seen)"),
                {"ids": ids, "stamps": stamps})
            if time.time() - _last_prune > 6 * 3600:
                await s.execute(text(f"DELETE FROM online_presence WHERE last_seen < now() - interval '{KEEP_DAYS} days'"))
                _last_prune = time.time()
            await s.commit()
        return len(ids)
    except Exception as exc:  # noqa: BLE001 — counting must never disturb the API
        for i, ts in batch.items():           # keep the marks for the next round
            if i not in _seen and len(_seen) < _MAX_PENDING:
                _seen[i] = ts
        logger.warning("online_presence_flush_failed: %s", type(exc).__name__)
        return 0


async def loop(session_factory) -> None:
    await asyncio.sleep(random.uniform(3, FLUSH_SECONDS))      # workers do not write at the same second
    while True:
        try:
            await flush(session_factory)
        except asyncio.CancelledError:
            raise
        except Exception:  # noqa: BLE001
            pass
        await asyncio.sleep(FLUSH_SECONDS)
