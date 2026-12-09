"""Silent «sync now» push to the phones that wait for a change (owner 09-12).

A debt, an invoice or any other operation recorded on one phone reaches the
relay at once, but the phones that wait for it — the merchant's other
devices, a linked employee, a linked customer or supplier — only fetched it
when their app was opened. The relay now tells those accounts' phones with a
data-only push; the app starts its background sync (Android: at once, app
closed or not; iPhone: when iOS lets a background push through).

The push carries nothing about the operation — only ``type=sync_wake``.
It is best effort and detached: a relay request never waits for it and
never fails because of it.
"""
from __future__ import annotations

import asyncio
import time
from typing import Iterable
from uuid import UUID

from app.core.logging import get_logger

logger = get_logger("sync_wake")

EVENT = "sync_wake"

# One wake per account in this window: a burst of operations is one sync
# (the woken phone keeps pulling for longer than this).
MIN_GAP_SECONDS = 20.0

_last: dict[UUID, float] = {}
_tasks: set[asyncio.Task] = set()


def _due(user: UUID, now: float) -> bool:
    last = _last.get(user)
    if last is not None and now - last < MIN_GAP_SECONDS:
        return False
    _last[user] = now
    if len(_last) > 20000:  # bounded: forget the oldest half
        for key, _ in sorted(_last.items(), key=lambda kv: kv[1])[:10000]:
            _last.pop(key, None)
    return True


def due_users(user_ids: Iterable[UUID | str | None]) -> list[UUID]:
    now = time.monotonic()
    out: list[UUID] = []
    for raw in user_ids or []:
        if not raw:
            continue
        try:
            user = raw if isinstance(raw, UUID) else UUID(str(raw))
        except (TypeError, ValueError):
            continue
        if user not in out and _due(user, now):
            out.append(user)
    return out


async def _send(users: list[UUID]) -> None:
    from app.core.database import async_session_factory
    from app.domain.services import push_service

    try:
        async with async_session_factory() as db:
            tokens = await push_service.tokens_for_users(db, users)
            if not tokens:
                return
            result = await asyncio.wait_for(
                asyncio.to_thread(push_service.send_wake_push, tokens), timeout=8.0)
            invalid = (result or {}).get("invalid_tokens") or []
            if invalid:
                await push_service.deactivate_tokens(db, invalid)
    except Exception as exc:  # noqa: BLE001 - never reaches the relay request
        logger.warning("sync_wake_failed", error=type(exc).__name__)


def wake(user_ids: Iterable[UUID | str | None]) -> None:
    """Ask the phones of these accounts to sync now. Returns immediately."""
    try:
        users = due_users(user_ids)
        if not users:
            return
        task = asyncio.get_running_loop().create_task(_send(users))
        _tasks.add(task)
        task.add_done_callback(_tasks.discard)
    except Exception as exc:  # noqa: BLE001
        logger.warning("sync_wake_not_started", error=type(exc).__name__)


def reset_for_tests() -> None:
    _last.clear()
