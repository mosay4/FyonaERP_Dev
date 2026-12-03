"""Create a module's tables once, safely (owner, 03-12). Right after a
restart many devices arrive together; each used to run CREATE TABLE IF NOT
EXISTS at the same moment and PostgreSQL refused the duplicates (HTTP 500).
Now: one coroutine per process (asyncio lock), one process at a time
(PostgreSQL advisory lock), in its own committed transaction, before the
request goes on.

The setup connection never comes from the request pool: under load every
waiting request already holds a pooled connection, so borrowing one more
from the same pool could wait for ever (stress test 03-12)."""
from __future__ import annotations

import asyncio
import hashlib
from typing import Awaitable, Callable

from sqlalchemy import text

_done: set[str] = set()
_locks: dict[str, asyncio.Lock] = {}


def _key(name: str) -> int:
    return int.from_bytes(hashlib.sha256(f"fyona-schema:{name}".encode()).digest()[:8], "big", signed=True)


async def ensure(name: str, conn, install: Callable[[object], Awaitable[None]]) -> None:
    if name in _done:
        return
    lock = _locks.setdefault(name, asyncio.Lock())
    async with lock:
        if name in _done:
            return
        from .leader import _lock_engine
        async with _lock_engine(conn.engine).begin() as own:
            if own.dialect.name == "postgresql":
                await own.execute(text("SELECT pg_advisory_xact_lock(:k)"), {"k": _key(name)})
            await install(own)
        _done.add(name)
