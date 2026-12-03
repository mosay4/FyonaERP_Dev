"""Wake-ups for the relay long poll (owner, 03-12: scale without changing
what the user sees).

A device that pulls with ``wait`` used to read the database every second
until something came (≈5 statements + one write a second per waiting
device). Now the waiting request sleeps on an in-process event; the write
that gives it work (push, snapshot hand-over, reset, retire) publishes the
key after its COMMIT on one Redis channel, and every server process wakes
its own waiters. Nothing about the data passes here: only "look again".

Safe by construction:
* the waiter registers BEFORE it reads the database, so a commit that lands
  between the read and the sleep still wakes it;
* while the channel is live a waiting pull reads the database once; a lost
  message only delays to the device's next pull (≤ 25 s), never loses;
* without Redis (down, not configured, tests) it is exactly the old
  one-second polling;
* no state that matters lives in a process: the inbox stays in PostgreSQL,
  so any number of server processes behind a balancer behave the same.
"""
from __future__ import annotations

import asyncio
import json
import logging
from contextlib import contextmanager
from typing import Iterator

logger = logging.getLogger("fyona.relay_wake")

CHANNEL = "fyona:relay-wake"
RECHECK_LIVE = 25.0
RECHECK_DOWN = 1.0

_waiters: dict[str, set[asyncio.Event]] = {}
_listener: asyncio.Task | None = None
_listener_loop: asyncio.AbstractEventLoop | None = None
_live = False
stats = {"notified": 0, "published": 0, "woken": 0, "listener_errors": 0}


def business_key(org) -> str:
    return f"b:{org}"


def personal_key(user) -> str:
    return f"p:{user}"


def live() -> bool:
    return _live


def recheck() -> float:
    return RECHECK_LIVE if _live else RECHECK_DOWN


def waiting() -> int:
    return sum(len(s) for s in _waiters.values())


@contextmanager
def listen(key: str) -> Iterator[asyncio.Event]:
    event = asyncio.Event()
    _waiters.setdefault(key, set()).add(event)
    _ensure_listener()
    try:
        yield event
    finally:
        group = _waiters.get(key)
        if group is not None:
            group.discard(event)
            if not group:
                _waiters.pop(key, None)


async def sleep(event: asyncio.Event, seconds: float) -> bool:
    """True when woken, False when the time ran out."""
    if seconds <= 0:
        return event.is_set()
    try:
        await asyncio.wait_for(event.wait(), timeout=seconds)
        return True
    except asyncio.TimeoutError:
        return False


def _wake_local(keys) -> None:
    for key in keys:
        for event in tuple(_waiters.get(str(key), ())):
            if not event.is_set():
                event.set()
                stats["woken"] += 1


async def notify(*keys: str) -> None:
    """Call AFTER the commit that gave someone work. Never raises."""
    keys = [k for k in keys if k]
    if not keys:
        return
    stats["notified"] += 1
    _wake_local(keys)
    try:
        from app.core.redis import get_redis
        redis = await get_redis()
        await asyncio.wait_for(redis.publish(CHANNEL, json.dumps(keys)), timeout=0.5)
        stats["published"] += 1
    except Exception:  # Redis down: the others fall back to polling
        pass


def _ensure_listener() -> None:
    global _listener, _listener_loop
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return
    if _listener is not None and _listener_loop is loop and not _listener.done():
        return
    _listener_loop = loop
    _listener = loop.create_task(_listen_forever(), name="relay-wake-listener")


async def _listen_forever() -> None:
    global _live
    backoff = 1.0
    while True:
        pubsub = None
        try:
            from app.core.redis import get_redis
            redis = await get_redis()
            pubsub = redis.pubsub()
            await asyncio.wait_for(pubsub.subscribe(CHANNEL), timeout=3)
            _live, backoff = True, 1.0
            async for message in pubsub.listen():
                if message.get("type") == "message":
                    try:
                        _wake_local(json.loads(message["data"]))
                    except (TypeError, ValueError):
                        pass
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            stats["listener_errors"] += 1
            if stats["listener_errors"] <= 3 or stats["listener_errors"] % 100 == 0:
                logger.warning("relay_wake_listener_down: %s", type(exc).__name__)
        finally:
            _live = False
            if pubsub is not None:
                try:
                    await pubsub.aclose()
                except Exception:
                    pass
        await asyncio.sleep(backoff)
        backoff = min(backoff * 2, 30.0)
