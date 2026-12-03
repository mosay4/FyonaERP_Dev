"""One runner for a background job across every server process (owner,
03-12: several processes or machines behind a balancer must not send the
same expiry notice twice or purge twice).

The job runs only in the process that holds a PostgreSQL advisory lock on a
dedicated connection. If that process dies its connection closes, the lock
is released and another process takes the job over within ``RETRY``
seconds. Nothing is kept in process memory. Without PostgreSQL advisory
locks (tests on SQLite) the job simply runs here, as before.
"""
from __future__ import annotations

import asyncio
import hashlib
import logging
from typing import Awaitable, Callable

from sqlalchemy import text

logger = logging.getLogger("fyona.leader")

RETRY = 30.0
held: set[str] = set()
_lock_engines: dict[int, object] = {}


def _lock_engine(engine):
    """Lock connections live outside the request pool (they are held for
    hours): a separate engine without a pool, one connection per job."""
    from sqlalchemy.ext.asyncio import create_async_engine
    from sqlalchemy.pool import NullPool
    key = id(engine)
    if key not in _lock_engines:
        _lock_engines[key] = create_async_engine(
            engine.url.render_as_string(hide_password=False), poolclass=NullPool)
    return _lock_engines[key]


def _lock_id(name: str) -> int:
    return int.from_bytes(hashlib.sha256(f"fyona-job:{name}".encode()).digest()[:8], "big", signed=True)


async def run_exclusive(name: str, job: Callable[[], Awaitable[None]], *, engine=None,
                        retry: float | None = None) -> None:
    """Run ``job`` here only while this process holds the lock for ``name``."""
    if engine is None:
        from app.core.database import engine as default_engine
        engine = default_engine
    if engine.dialect.name != "postgresql":
        await job()
        return
    while True:
        try:
            async with _lock_engine(engine).connect() as conn:
                got = (await conn.execute(text("SELECT pg_try_advisory_lock(:k)"),
                                          {"k": _lock_id(name)})).scalar()
                await conn.commit()
                if got:
                    held.add(name)
                    logger.info("leader_acquired %s", name)
                    try:
                        await job()
                        return
                    finally:
                        held.discard(name)
                        try:
                            await conn.execute(text("SELECT pg_advisory_unlock(:k)"), {"k": _lock_id(name)})
                            await conn.commit()
                        except Exception:
                            pass
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("leader_lock_unavailable %s: %s", name, type(exc).__name__)
        await asyncio.sleep(RETRY if retry is None else retry)
