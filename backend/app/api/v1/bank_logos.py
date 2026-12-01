"""FYONA Bank Logo Engine — directory lookup and verified logos.

Only public data lives here (institutions and their official logos). The
name a user typed is used for the lookup and never stored.
"""

from __future__ import annotations

from typing import Optional
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.deps import get_current_user_uuid
from app.core.database import get_db
from app.domain.services import bank_logo_engine as engine

router = APIRouter()


def _public(e: dict) -> dict:
    return {k: e.get(k) for k in ("id", "country", "type", "en", "ar", "aliases", "wd")
            if e.get(k) is not None}


@router.get("/lookup", summary="مطابقة اسم مؤسسة مالية مع الدليل")
async def lookup(q: str = Query(min_length=1, max_length=80),
                 country: Optional[str] = Query(default=None, pattern=r"^[A-Z]{2}$"),
                 discover: bool = True,
                 _user: UUID = Depends(get_current_user_uuid),
                 db: AsyncSession = Depends(get_db)):
    conn = await db.connection()
    await engine.install(conn)
    m = engine.match(q, country, await engine.extras(conn))
    entry = m.entry
    if entry is None and discover and m.confidence < 0.6:
        entry = await engine.discover_institution(conn, q, country)
    await db.commit()
    return {"institution": _public(entry) if entry else None,
            "confidence": 1.0 if entry is not None and m.entry is None else m.confidence,
            "candidates": [{**_public(e), "score": s} for e, s in m.candidates]}


@router.get("/{institution_id}", summary="الشعار الرسمي الموثّق")
async def logo(institution_id: str, request: Request,
               _user: UUID = Depends(get_current_user_uuid),
               db: AsyncSession = Depends(get_db)):
    if not institution_id.replace("-", "").isalnum() or len(institution_id) > 80:
        raise HTTPException(404, {"code": "no_logo"})
    conn = await db.connection()
    found = await engine.logo(conn, institution_id)
    await db.commit()
    if not found:
        raise HTTPException(404, {"code": "no_logo"})
    etag = f'"{found["sha"]}"'
    if request.headers.get("if-none-match") == etag:
        return Response(status_code=304, headers={"ETag": etag})
    return Response(content=found["png"], media_type="image/png",
                    headers={"ETag": etag, "X-Logo-Source": found["source"] or "",
                             "Cache-Control": "private, max-age=86400"})
