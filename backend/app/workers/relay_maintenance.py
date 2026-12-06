"""Hourly Business relay maintenance (03-12): the 90-day retention, and the
removal of operations every device already acknowledged. Nothing that a
device still waits for is deleted before the retention; a device that misses
an operation that way is asked for a full copy when it returns."""

from __future__ import annotations

import asyncio

from sqlalchemy import text

from app.core.database import async_session_factory
from app.core.logging import get_logger

logger = get_logger("relay_maintenance")


async def purge_business_relay_once() -> int:
    from app.domain.services import business_relay

    async with async_session_factory() as db:
        if db.get_bind().dialect.name != "postgresql":
            return 0
        conn = await db.connection()
        if not await conn.scalar(text("SELECT to_regclass('business_relay_ops') IS NOT NULL")):
            return 0
        purged = await business_relay.purge_expired(conn)
        # Security round 06-12: the peer relay's 90-day retention was defined
        # but never scheduled; undelivered (sealed) copies now expire too.
        if await conn.scalar(text("SELECT to_regclass('business_peer_transit') IS NOT NULL")):
            from app.domain.services import business_peer_relay
            purged += await business_peer_relay.purge_expired(conn)
        await db.commit()
        return purged


async def scheduler(interval: float = 3600.0) -> None:
    await asyncio.sleep(120)
    while True:
        try:
            logger.info("business_relay_purge", purged=await purge_business_relay_once())
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # pragma: no cover - keep the loop alive
            logger.warning("business_relay_purge_failed", error=str(exc))
        await asyncio.sleep(interval)
