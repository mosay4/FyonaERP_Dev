"""FYONA update management (owner, 02-12 — round 2).

Releases per platform (android / ios / windows): version, build, optional or
forced, Arabic/English «what's new» bullets, staged rollout (0–100 %) and a
halt switch for a bad version. Stored as platform configuration (no user
data). The app asks ``GET /app/update`` — public, cheap, never required:
a failed check never blocks the app.

Staged rollout is deterministic per install: the same device stays in or out
of a stage as the percentage grows. Windows packages are uploaded here and
served from this server with their SHA-256 and size, which the app verifies
before it runs anything.
"""
from __future__ import annotations

import hashlib
import os
import re
import uuid
from datetime import datetime, timezone
from typing import Optional

from fastapi import APIRouter, Depends, File, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncSession

from ...api.deps import require_admin_perm
from ...api.responses import ok
from ...core.database import get_db
from ...core.paths import UPLOAD_ROOT
from ...domain.services.admin_settings_service import AdminSettingsService

router = APIRouter()

KEY = "app_releases"
PLATFORMS = ("android", "ios", "windows")
KINDS = ("optional", "forced")
STATUSES = ("active", "halted")
PACKAGE_DIR = "app_releases"
MAX_PACKAGE = 400 * 1024 * 1024
_VERSION = re.compile(r"^\d{1,4}\.\d{1,4}\.\d{1,4}$")


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


async def _load(db: AsyncSession) -> list[dict]:
    rows = await AdminSettingsService(db)._get_json(KEY, [])
    return rows if isinstance(rows, list) else []


async def _save(db: AsyncSession, rows: list[dict]) -> None:
    await AdminSettingsService(db)._set_json(KEY, rows)


def bucket(install_id: str, release_id: str) -> int:
    """0–99, stable for one install and one release."""
    h = hashlib.sha256(f"{install_id}:{release_id}".encode()).digest()
    return int.from_bytes(h[:4], "big") % 100


def in_rollout(rel: dict, install_id: str) -> bool:
    pct = int(rel.get("rollout", 100))
    if pct >= 100:
        return True
    if pct <= 0 or not install_id:
        return False
    return bucket(install_id, rel["id"]) < pct


def decide(rows: list[dict], platform: str, build: int, install_id: str) -> dict:
    """The update this install should see, and the notes of its own build."""
    mine = [r for r in rows if r.get("platform") == platform]
    current = next((r for r in mine if int(r.get("build", 0)) == build), None)
    newer = [r for r in mine if r.get("status") == "active" and int(r.get("build", 0)) > build
             and in_rollout(r, install_id)]
    update = None
    if newer:
        best = max(newer, key=lambda r: int(r["build"]))
        # Skipping past a forced release keeps it forced; a halted (bad)
        # installed version must move to the good one.
        forced = any(r.get("kind") == "forced" for r in newer) or (
            current is not None and current.get("status") == "halted")
        update = {
            "id": best["id"], "version": best["version"], "build": int(best["build"]),
            "kind": "forced" if forced else "optional",
            "notes_ar": best.get("notes_ar") or [], "notes_en": best.get("notes_en") or [],
            "store_url": best.get("store_url") or None,
        }
        pkg = best.get("package") if platform == "windows" else None
        if platform == "windows":
            if not pkg:
                update = None  # nothing to install yet
            else:
                update.update({"download_path": f"/app/update/package/{best['id']}",
                               "sha256": pkg["sha256"], "size": pkg["size"],
                               "file_ext": os.path.splitext(pkg["file"])[1]})
    whats_new = None
    if current is not None and (current.get("notes_ar") or current.get("notes_en")):
        whats_new = {"version": current["version"], "build": int(current["build"]),
                     "notes_ar": current.get("notes_ar") or [], "notes_en": current.get("notes_en") or []}
    return {"update": update, "whats_new": whats_new}


# ── public: the app's check ─────────────────────────────────────────────────

@router.get("/app/update")
async def check_update(
    platform: str = Query(..., max_length=16),
    build: int = Query(..., ge=0, le=10**9),
    install_id: str = Query("", max_length=80),
    db: AsyncSession = Depends(get_db),
):
    if platform not in PLATFORMS:
        raise HTTPException(400, detail="منصة غير معروفة")
    return ok(decide(await _load(db), platform, build, install_id))


@router.get("/app/update/package/{release_id}")
async def download_package(release_id: str, db: AsyncSession = Depends(get_db)):
    rel = next((r for r in await _load(db) if r.get("id") == release_id), None)
    pkg = (rel or {}).get("package")
    if not rel or rel.get("status") != "active" or not pkg:
        raise HTTPException(404, detail="الحزمة غير متاحة")
    path = os.path.join(UPLOAD_ROOT, PACKAGE_DIR, os.path.basename(pkg["file"]))
    if not os.path.isfile(path):
        raise HTTPException(404, detail="الحزمة غير متاحة")
    return FileResponse(path, media_type="application/octet-stream",
                        filename=f"FYONA-{rel['version']}-setup{os.path.splitext(pkg['file'])[1]}",
                        headers={"X-Content-SHA256": pkg["sha256"], "Cache-Control": "no-store"})


# ── admin: «إدارة التحديثات» ────────────────────────────────────────────────

def _bullets(v) -> list[str]:
    if v is None:
        return []
    items = v if isinstance(v, list) else str(v).splitlines()
    out = [str(x).strip().lstrip("-•·* ").strip() for x in items]
    out = [x for x in out if x]
    if len(out) > 20 or any(len(x) > 300 for x in out):
        raise HTTPException(400, detail="الملاحظات: 20 نقطة كحد أقصى و300 حرف لكل نقطة")
    return out


class ReleaseIn(BaseModel):
    platform: str
    version: str = Field(..., max_length=20)
    build: int = Field(..., ge=1, le=10**9)
    kind: str = "optional"
    notes_ar: list[str] | str | None = None
    notes_en: list[str] | str | None = None
    rollout: int = Field(100, ge=0, le=100)
    store_url: Optional[str] = Field(None, max_length=300)


class ReleasePatch(BaseModel):
    kind: Optional[str] = None
    notes_ar: list[str] | str | None = None
    notes_en: list[str] | str | None = None
    rollout: Optional[int] = Field(None, ge=0, le=100)
    status: Optional[str] = None
    store_url: Optional[str] = Field(None, max_length=300)


def _check_store_url(u: Optional[str]) -> Optional[str]:
    if not u:
        return None
    if not re.match(r"^https://(play\.google\.com|apps\.apple\.com)/", u):
        raise HTTPException(400, detail="رابط المتجر يجب أن يكون من Google Play أو App Store")
    return u


def _require_ios_store_url(platform: str, url: Optional[str]) -> None:
    """An iPhone can only update from the App Store: an iOS release without
    its link showed nothing at all on iPhones (owner 05-12)."""
    if platform == "ios" and not url:
        raise HTTPException(400, detail="رابط App Store مطلوب لإصدارات iOS")


@router.get("/admin/app-releases")
async def list_releases(db: AsyncSession = Depends(get_db), _=Depends(require_admin_perm("admin_controls", "read"))):
    rows = sorted(await _load(db), key=lambda r: (r.get("platform", ""), -int(r.get("build", 0))))
    return ok({"releases": rows})


@router.post("/admin/app-releases")
async def create_release(body: ReleaseIn, db: AsyncSession = Depends(get_db),
                         _=Depends(require_admin_perm("admin_controls", "update"))):
    if body.platform not in PLATFORMS or body.kind not in KINDS:
        raise HTTPException(400, detail="منصة أو نوع غير صالح")
    if not _VERSION.match(body.version):
        raise HTTPException(400, detail="رقم الإصدار بصيغة 1.4.134")
    _require_ios_store_url(body.platform, _check_store_url(body.store_url))
    rows = await _load(db)
    if any(r["platform"] == body.platform and int(r["build"]) == body.build for r in rows):
        raise HTTPException(409, detail="هذا الرقم موجود لهذه المنصة")
    rel = {"id": uuid.uuid4().hex[:12], "platform": body.platform, "version": body.version,
           "build": body.build, "kind": body.kind, "notes_ar": _bullets(body.notes_ar),
           "notes_en": _bullets(body.notes_en), "rollout": body.rollout, "status": "active",
           "store_url": _check_store_url(body.store_url), "created_at": _now(), "package": None}
    rows.append(rel)
    await _save(db, rows)
    return ok({"release": rel})


@router.put("/admin/app-releases/{release_id}")
async def update_release(release_id: str, body: ReleasePatch, db: AsyncSession = Depends(get_db),
                         _=Depends(require_admin_perm("admin_controls", "update"))):
    rows = await _load(db)
    rel = next((r for r in rows if r.get("id") == release_id), None)
    if rel is None:
        raise HTTPException(404, detail="الإصدار غير موجود")
    patch = body.model_dump(exclude_unset=True)
    if "kind" in patch and patch["kind"] not in KINDS:
        raise HTTPException(400, detail="نوع غير صالح")
    if "status" in patch and patch["status"] not in STATUSES:
        raise HTTPException(400, detail="حالة غير صالحة")
    for k in ("notes_ar", "notes_en"):
        if k in patch:
            patch[k] = _bullets(patch[k])
    if "store_url" in patch:
        patch["store_url"] = _check_store_url(patch["store_url"])
        _require_ios_store_url(rel.get("platform", ""), patch["store_url"])
    rel.update(patch)
    rel["updated_at"] = _now()
    if patch.get("status") == "halted":
        rel["halted_at"] = _now()
    await _save(db, rows)
    return ok({"release": rel})


@router.delete("/admin/app-releases/{release_id}")
async def delete_release(release_id: str, db: AsyncSession = Depends(get_db),
                         _=Depends(require_admin_perm("admin_controls", "update"))):
    rows = await _load(db)
    rel = next((r for r in rows if r.get("id") == release_id), None)
    if rel is None:
        raise HTTPException(404, detail="الإصدار غير موجود")
    if rel.get("package"):
        path = os.path.join(UPLOAD_ROOT, PACKAGE_DIR, os.path.basename(rel["package"]["file"]))
        try:
            os.remove(path)
        except OSError:
            pass
    await _save(db, [r for r in rows if r.get("id") != release_id])
    return ok({"deleted": release_id})


@router.post("/admin/app-releases/{release_id}/package")
async def upload_package(release_id: str, package: UploadFile = File(...), db: AsyncSession = Depends(get_db),
                         _=Depends(require_admin_perm("admin_controls", "update"))):
    rows = await _load(db)
    rel = next((r for r in rows if r.get("id") == release_id), None)
    if rel is None or rel.get("platform") != "windows":
        raise HTTPException(404, detail="حزمة الويندوز لإصدار ويندوز فقط")
    ext = os.path.splitext(package.filename or "")[1].lower()
    if ext not in (".exe", ".msix"):
        raise HTTPException(400, detail="الحزمة: exe أو msix")
    folder = os.path.join(UPLOAD_ROOT, PACKAGE_DIR)
    os.makedirs(folder, exist_ok=True)
    name = f"{release_id}_{uuid.uuid4().hex}{ext}"
    path = os.path.join(folder, name)
    digest, size = hashlib.sha256(), 0
    try:
        with open(path, "wb") as f:
            while chunk := await package.read(1024 * 1024):
                size += len(chunk)
                if size > MAX_PACKAGE:
                    raise HTTPException(413, detail="الحزمة أكبر من 400 ميجا")
                digest.update(chunk)
                f.write(chunk)
    except BaseException:
        try:
            os.remove(path)
        except OSError:
            pass
        raise
    old = rel.get("package")
    rel["package"] = {"file": name, "sha256": digest.hexdigest(), "size": size, "uploaded_at": _now()}
    await _save(db, rows)
    if old:
        try:
            os.remove(os.path.join(folder, os.path.basename(old["file"])))
        except OSError:
            pass
    return ok({"release": rel})
