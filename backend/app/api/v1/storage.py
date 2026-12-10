"""Cloudflare R2 access for devices — presigned URLs only, never file bytes.

The server decides the tenant from the caller's own credentials (never from
the request): a device can only ever reach

* ``t/o_<org>/…``  its active company (Business; the business path guard
  checks the branch token, live membership and subscription first),
* ``t/u_<user>/…`` its own Personal space,
* ``t/c_<link>/…`` a chat it takes part in.

Areas:  ``m`` = media (content-addressed by SHA-256; images, audio, video,
documents) and ``b`` = encrypted backups (Business backups: owner only).
URLs live 10 minutes (upload) / 5 minutes (download), and the upload URL
signs content-type and content-length so nothing else can be written there.
"""

from __future__ import annotations

import re
from typing import Literal, Optional
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncSession

from ...core import r2
from ...core.database import get_db
from ...core.logging import get_logger
from ..deps import get_current_org_id, get_current_user_uuid

router = APIRouter(tags=["Storage"])
logger = get_logger("storage_api")

UPLOAD_TTL = 600
DOWNLOAD_TTL = 300
_SHA = re.compile(r"^[0-9a-f]{64}$")
_BACKUP_ID = re.compile(r"^[a-z0-9-]{8,64}$")
_PART = re.compile(r"^[a-z0-9._-]{1,80}$")

# Upper bounds per kind (bytes). Backups are uploaded in parts.
_LIMITS = {
    "image": 25 * 1024 * 1024,
    "audio": 60 * 1024 * 1024,
    "video": 400 * 1024 * 1024,
    "document": 60 * 1024 * 1024,
    "backup": 64 * 1024 * 1024,
}


def _kind(content_type: str) -> str:
    ct = (content_type or "").lower()
    for k in ("image", "audio", "video"):
        if ct.startswith(k + "/"):
            return k
    return "document"


class _Target(BaseModel):
    area: Literal["m", "b"]
    sha256: Optional[str] = None  # media
    backup_id: Optional[str] = None  # backup
    part: Optional[str] = None  # backup


class UploadIn(_Target):
    size: int = Field(gt=0)
    content_type: str = Field(default="application/octet-stream", max_length=120)


class DownloadIn(_Target):
    pass


def _cfg() -> r2.R2Config:
    try:
        return r2.R2Config.from_env()
    except r2.R2NotConfigured:
        raise HTTPException(503, detail={"code": "storage_unavailable",
                                         "message": "التخزين السحابي غير مهيأ"})


def _key(tenant: str, t: _Target) -> str:
    if t.area == "m":
        if not t.sha256 or not _SHA.match(t.sha256):
            raise HTTPException(422, detail={"code": "bad_sha256", "message": "بصمة غير صالحة"})
        return f"t/{tenant}/m/{t.sha256}"
    if not t.backup_id or not _BACKUP_ID.match(t.backup_id) or not t.part or not _PART.match(t.part):
        raise HTTPException(422, detail={"code": "bad_backup_ref", "message": "مرجع نسخة غير صالح"})
    return f"t/{tenant}/b/{t.backup_id}/{t.part}"


async def _upload(tenant: str, body: UploadIn) -> dict:
    kind = "backup" if body.area == "b" else _kind(body.content_type)
    if body.size > _LIMITS[kind]:
        raise HTTPException(413, detail={"code": "too_large", "message": "الملف أكبر من الحد المسموح",
                                         "limit": _LIMITS[kind]})
    cfg = _cfg()
    key = _key(tenant, body)
    if body.area == "m":
        # Content-addressed: the same file is never stored twice per tenant.
        try:
            existing = await r2.head(cfg, key)
        except Exception:
            existing = None
        if existing == body.size:
            return {"success": True, "data": {"exists": True, "key_ref": body.sha256}}
    headers = {"content-type": body.content_type, "content-length": str(body.size)}
    url = r2.presign(cfg, "PUT", key, expires=UPLOAD_TTL, headers=headers)
    return {"success": True, "data": {"exists": False, "url": url, "method": "PUT",
                                      "headers": headers, "expires_in": UPLOAD_TTL}}


async def _commit(tenant: str, body: UploadIn) -> dict:
    cfg = _cfg()
    size = await r2.head(cfg, _key(tenant, body))
    if size is None or size != body.size:
        raise HTTPException(409, detail={"code": "upload_incomplete",
                                         "message": "الرفع لم يكتمل", "stored": size})
    return {"success": True, "data": {"stored": size}}


async def _download(tenant: str, body: DownloadIn) -> dict:
    cfg = _cfg()
    url = r2.presign(cfg, "GET", _key(tenant, body), expires=DOWNLOAD_TTL)
    return {"success": True, "data": {"url": url, "expires_in": DOWNLOAD_TTL}}


async def _list_backups(tenant: str) -> dict:
    cfg = _cfg()
    rows = await r2.list_objects(cfg, f"t/{tenant}/b/")
    backups: dict[str, dict] = {}
    for key, size, when in rows:
        parts = key.split("/")
        if len(parts) < 5:
            continue
        b = backups.setdefault(parts[3], {"backup_id": parts[3], "parts": 0, "bytes": 0, "complete": False,
                                          "media_complete": False, "updated": ""})
        b["parts"] += 1
        b["bytes"] += size
        # When the set last changed (continuous backup keeps adding to it).
        if when > b["updated"]:
            b["updated"] = when
        if parts[4] == "manifest.enc":
            b["complete"] = True  # the data: restorable
        if parts[4] == "media.done":
            b["media_complete"] = True  # and every picture it lists
    return {"success": True, "data": {"backups": sorted(backups.values(), key=lambda b: b["backup_id"])}}


async def _delete_backup(tenant: str, backup_id: str) -> dict:
    if not _BACKUP_ID.match(backup_id):
        raise HTTPException(422, detail={"code": "bad_backup_ref", "message": "مرجع نسخة غير صالح"})
    cfg = _cfg()
    rows = await r2.list_prefix(cfg, f"t/{tenant}/b/{backup_id}/")
    keys = [key for key, _ in rows]
    try:
        await r2.delete_many(cfg, keys)
    except Exception:
        # Fallback: one by one, several at a time.
        import asyncio
        for i in range(0, len(keys), 32):
            await asyncio.gather(*(r2.delete(cfg, k) for k in keys[i:i + 32]))
    return {"success": True, "data": {"deleted": len(keys)}}


# ── Personal + chat (/storage) ────────────────────────────────────────────

class ScopeIn(BaseModel):
    section: Literal["personal", "chat"] = "personal"
    link_id: Optional[UUID] = None


async def _personal_tenant(db: AsyncSession, user_id: UUID, scope: ScopeIn, area: str) -> str:
    if scope.section == "personal":
        return f"u_{user_id.hex}"
    if area != "m" or scope.link_id is None:
        raise HTTPException(422, detail={"code": "bad_scope", "message": "نطاق غير صالح"})
    from ...domain.services import chat_service
    try:
        await chat_service.conversation_info(db, user_id, scope.link_id)
    except ValueError:
        raise HTTPException(403, detail={"code": "forbidden", "message": "لا تملك صلاحية هذه المحادثة"})
    return f"c_{scope.link_id.hex}"


class PUploadIn(UploadIn, ScopeIn):
    pass


class PDownloadIn(DownloadIn, ScopeIn):
    pass


@router.post("/storage/upload-url")
async def personal_upload(body: PUploadIn, user_id: UUID = Depends(get_current_user_uuid),
                          db: AsyncSession = Depends(get_db)):
    return await _upload(await _personal_tenant(db, user_id, body, body.area), body)


@router.post("/storage/commit")
async def personal_commit(body: PUploadIn, user_id: UUID = Depends(get_current_user_uuid),
                          db: AsyncSession = Depends(get_db)):
    return await _commit(await _personal_tenant(db, user_id, body, body.area), body)


@router.post("/storage/download-url")
async def personal_download(body: PDownloadIn, user_id: UUID = Depends(get_current_user_uuid),
                            db: AsyncSession = Depends(get_db)):
    return await _download(await _personal_tenant(db, user_id, body, body.area), body)


@router.get("/storage/backups")
async def personal_backups(user_id: UUID = Depends(get_current_user_uuid)):
    return await _list_backups(f"u_{user_id.hex}")


@router.delete("/storage/backups/{backup_id}")
async def personal_backup_delete(backup_id: str, user_id: UUID = Depends(get_current_user_uuid)):
    return await _delete_backup(f"u_{user_id.hex}", backup_id)


# ── Business (/business-storage — behind the business path guard) ─────────

async def _business_tenant(db: AsyncSession, user_id: UUID, org_id: str, area: str) -> str:
    if area == "b":
        # A Business backup holds every branch: the owner only.
        from ...domain.services.branch_service import require_owner
        await require_owner(db, user_id, org_id)
    return f"o_{UUID(str(org_id)).hex}"


@router.post("/business-storage/upload-url")
async def business_upload(body: UploadIn, org_id: str = Depends(get_current_org_id),
                          user_id: UUID = Depends(get_current_user_uuid),
                          db: AsyncSession = Depends(get_db)):
    return await _upload(await _business_tenant(db, user_id, org_id, body.area), body)


@router.post("/business-storage/commit")
async def business_commit(body: UploadIn, org_id: str = Depends(get_current_org_id),
                          user_id: UUID = Depends(get_current_user_uuid),
                          db: AsyncSession = Depends(get_db)):
    return await _commit(await _business_tenant(db, user_id, org_id, body.area), body)


@router.post("/business-storage/download-url")
async def business_download(body: DownloadIn, org_id: str = Depends(get_current_org_id),
                            user_id: UUID = Depends(get_current_user_uuid),
                            db: AsyncSession = Depends(get_db)):
    return await _download(await _business_tenant(db, user_id, org_id, body.area), body)


class BatchUploadIn(BaseModel):
    """Many parts of one backup at once (a backup with thousands of product
    pictures was thousands of one-by-one requests: slow, and it broke)."""
    items: list[UploadIn] = Field(min_length=1, max_length=200)


class BatchDownloadIn(BaseModel):
    items: list[DownloadIn] = Field(min_length=1, max_length=200)


async def _batch(tenant: str, items: list, one) -> dict:
    out = []
    for it in items:
        if it.area != "b":
            raise HTTPException(422, detail={"code": "backup_parts_only", "message": "أجزاء النسخ الاحتياطية فقط"})
        out.append((await one(tenant, it))["data"])
    return {"success": True, "data": {"items": out}}


@router.post("/business-storage/upload-urls")
async def business_upload_many(body: BatchUploadIn, org_id: str = Depends(get_current_org_id),
                               user_id: UUID = Depends(get_current_user_uuid),
                               db: AsyncSession = Depends(get_db)):
    return await _batch(await _business_tenant(db, user_id, org_id, "b"), body.items, _upload)


@router.post("/business-storage/download-urls")
async def business_download_many(body: BatchDownloadIn, org_id: str = Depends(get_current_org_id),
                                 user_id: UUID = Depends(get_current_user_uuid),
                                 db: AsyncSession = Depends(get_db)):
    return await _batch(await _business_tenant(db, user_id, org_id, "b"), body.items, _download)


class CopyPartsIn(BaseModel):
    """Parts an earlier backup of the same account already holds, copied
    inside the storage into a new backup (never uploaded again)."""
    from_backup: str
    to_backup: str
    parts: list[str] = Field(min_length=1, max_length=200)


async def _copy_parts(tenant: str, body: CopyPartsIn) -> dict:
    cfg = _cfg()
    done = []
    import asyncio
    sem = asyncio.Semaphore(16)

    async def one(part: str):
        src = _key(tenant, _Target(area="b", backup_id=body.from_backup, part=part))
        dst = _key(tenant, _Target(area="b", backup_id=body.to_backup, part=part))
        async with sem:
            try:
                await r2.copy(cfg, src, dst)
                done.append(part)
            except Exception:
                pass  # the phone uploads it instead

    await asyncio.gather(*(one(p) for p in body.parts))
    return {"success": True, "data": {"copied": sorted(done)}}


@router.post("/business-storage/copy-parts")
async def business_copy_parts(body: CopyPartsIn, org_id: str = Depends(get_current_org_id),
                              user_id: UUID = Depends(get_current_user_uuid),
                              db: AsyncSession = Depends(get_db)):
    return await _copy_parts(await _business_tenant(db, user_id, org_id, "b"), body)


@router.get("/business-storage/backups")
async def business_backups(org_id: str = Depends(get_current_org_id),
                           user_id: UUID = Depends(get_current_user_uuid),
                           db: AsyncSession = Depends(get_db)):
    return await _list_backups(await _business_tenant(db, user_id, org_id, "b"))


@router.delete("/business-storage/backups/{backup_id}")
async def business_backup_delete(backup_id: str, org_id: str = Depends(get_current_org_id),
                                 user_id: UUID = Depends(get_current_user_uuid),
                                 db: AsyncSession = Depends(get_db)):
    return await _delete_backup(await _business_tenant(db, user_id, org_id, "b"), backup_id)


@router.get("/business-storage/account-key")
async def business_account_key(org_id: str = Depends(get_current_org_id),
                               user_id: UUID = Depends(get_current_user_uuid),
                               db: AsyncSession = Depends(get_db)):
    """The organisation's backup encryption key — the owner only (a branch
    backup holds the business's money). See core/backup_keys.py."""
    from ...domain.services.branch_service import require_owner
    from ...core.backup_keys import account_key
    await require_owner(db, user_id, org_id)
    return {"success": True, "data": {"key": account_key("o", UUID(str(org_id))), "v": 1}}


# ── Relay (owner 08-12) ────────────────────────────────────────────────────
# Pictures, videos, voice notes and files never reached the other side: the
# phones could not reach Cloudflare R2 directly (132 upload URLs signed, not
# one upload ever confirmed), so nothing was ever sent. The phone first tries
# R2 itself; when that network path fails it sends the SAME presigned request
# through this API, which it always reaches. The bytes are already encrypted
# on the phone (the key never leaves it) and are not kept here: they stream
# straight on to R2 / back to the phone.

_RELAY_CHUNK = 256 * 1024
_RELAY_MAX = max(_LIMITS.values()) + (1 << 20)


def _relay_target(request: Request) -> str:
    """The presigned R2 URL this server issued: our host, our bucket, a
    tenant key, signed. Anything else is refused (never an open proxy)."""
    from urllib.parse import urlsplit, parse_qs

    raw = (request.headers.get("x-relay-url") or "").strip()
    cfg = _cfg()
    try:
        u = urlsplit(raw)
        q = parse_qs(u.query)
    except ValueError:
        u, q = None, {}
    if (u is None or u.scheme != "https" or u.hostname != cfg.host or u.port not in (None, 443)
            or not u.path.startswith(f"/{cfg.bucket}/t/") or ".." in u.path
            or "X-Amz-Signature" not in q or "X-Amz-Expires" not in q):
        raise HTTPException(400, detail={"code": "bad_relay_url", "message": "رابط غير صالح"})
    return raw


def _relay_client(read_timeout: float) -> "httpx.AsyncClient":
    import httpx

    return httpx.AsyncClient(timeout=httpx.Timeout(30.0, read=read_timeout, write=read_timeout))


@router.put("/storage/relay")
async def relay_upload(request: Request, user_id: UUID = Depends(get_current_user_uuid)):
    url = _relay_target(request)
    try:
        length = int(request.headers.get("content-length") or "")
    except ValueError:
        raise HTTPException(411, detail={"code": "length_required", "message": "الحجم مطلوب"})
    if length <= 0 or length > _RELAY_MAX:
        raise HTTPException(413, detail={"code": "too_large", "message": "الملف أكبر من الحد المسموح"})
    content_type = request.headers.get("content-type") or "application/octet-stream"
    received = 0

    async def body():
        nonlocal received
        async for chunk in request.stream():
            received += len(chunk)
            if received > length:
                raise HTTPException(400, detail={"code": "size_mismatch", "message": "حجم غير مطابق"})
            yield chunk

    import httpx
    from starlette.requests import ClientDisconnect

    try:
        async with _relay_client(900.0) as client:
            r = await client.put(url, content=body(),
                                 headers={"content-type": content_type, "content-length": str(length)})
    except ClientDisconnect:
        # The phone left mid-upload (admin monitor 10-12: this was a 500).
        raise HTTPException(400, detail={"code": "upload_interrupted", "message": "انقطع الرفع"})
    except httpx.HTTPError as exc:
        # The storage side dropped the connection: the phone retries.
        logger.warning("relay upload: storage connection failed: %s", type(exc).__name__)
        raise HTTPException(502, detail={"code": "storage_unreachable", "message": "التخزين غير متاح"})
    if r.status_code != 200:
        logger.warning("relay upload refused by storage: %s", r.status_code)
        raise HTTPException(502 if r.status_code >= 500 else 409,
                            detail={"code": "storage_refused", "message": "تعذّر حفظ الملف",
                                    "status": r.status_code})
    return {"success": True, "data": {"stored": received}}


@router.get("/storage/relay")
async def relay_download(request: Request, user_id: UUID = Depends(get_current_user_uuid)):
    from fastapi.responses import StreamingResponse

    url = _relay_target(request)
    client = _relay_client(300.0)
    try:
        upstream = await client.send(client.build_request("GET", url), stream=True)
    except Exception:
        await client.aclose()
        raise HTTPException(502, detail={"code": "storage_unreachable", "message": "التخزين غير متاح"})
    if upstream.status_code != 200:
        status = upstream.status_code
        await upstream.aclose()
        await client.aclose()
        # 404 = gone for good; anything else (an expired link: 403) is retried
        # by the phone with a fresh one.
        raise HTTPException(404 if status == 404 else 502,
                            detail={"code": "not_found" if status == 404 else "storage_error",
                                    "message": "الملف غير موجود" if status == 404 else "تعذّر التحميل"})

    async def stream():
        try:
            async for chunk in upstream.aiter_bytes(_RELAY_CHUNK):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    headers = {"cache-control": "no-store"}
    if upstream.headers.get("content-length"):
        headers["content-length"] = upstream.headers["content-length"]
    return StreamingResponse(stream(), media_type="application/octet-stream", headers=headers)
