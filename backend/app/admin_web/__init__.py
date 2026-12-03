"""FYONA admin panel served by the API process itself (QA).

* `/fyona-admin/`            → the single-page panel (static files).
* `/fyona-admin/session`     → sign in / who am I / sign out.
* `/fyona-admin/api/{path}`  → the admin API, called IN-PROCESS: the request
  is handed to the same ASGI app with a scope flag (`fyona_admin_internal`)
  that no network request can set, plus a per-boot random master key that is
  never written anywhere. `/api/v1/admin` stays closed to the internet.

Sign-in: one panel account whose password is stored only as a PBKDF2 hash
(env `FYONA_ADMIN_PANEL_USER` / `FYONA_ADMIN_PANEL_HASH`). A successful sign-in
sets an HttpOnly, Secure, SameSite=Strict cookie signed with a key derived
from the server's JWT secret, valid 30 days and renewed while used, so the
admin stays signed in until the browser's cookies are cleared. Failed
attempts are limited per IP (5 in 15 minutes → 15-minute lock).
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import time
from pathlib import Path
from typing import Optional

from fastapi import FastAPI, Request
from fastapi.responses import FileResponse, JSONResponse, RedirectResponse, Response

STATIC = Path(__file__).resolve().parent / "static"
PREFIX = "/fyona-admin"
COOKIE = "fyona_admin"
SESSION_DAYS = 30
RENEW_AFTER = 24 * 3600
_MAX_FAILS = 5
_FAIL_WINDOW = 15 * 60
_LOCK_SECONDS = 15 * 60
_fails: dict[str, list[float]] = {}
_locked: dict[str, float] = {}
_identity = {"ready": False}


# ── password hash: pbkdf2$sha256$<iterations>$<salt b64>$<hash b64> ──
def hash_password(password: str, *, iterations: int = 390_000) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    return "pbkdf2$sha256$%d$%s$%s" % (
        iterations, base64.b64encode(salt).decode(), base64.b64encode(dk).decode())


def check_password(password: str, stored: str) -> bool:
    try:
        _algo, digest, iters, salt_b64, hash_b64 = stored.split("$")
        dk = hashlib.pbkdf2_hmac(digest, password.encode(), base64.b64decode(salt_b64), int(iters))
        return hmac.compare_digest(dk, base64.b64decode(hash_b64))
    except Exception:
        return False


# ── signed session cookie ──
def _cookie_key() -> bytes:
    from app.core.config import settings
    secret = (settings.JWT_SECRET_KEY or "").encode()
    return hmac.new(secret, b"fyona-admin-panel-cookie-v1", hashlib.sha256).digest()


def _b64(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def _unb64(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def make_token(user: str, *, now: Optional[float] = None) -> str:
    now = now or time.time()
    body = _b64(json.dumps({"u": user, "iat": int(now), "exp": int(now + SESSION_DAYS * 86400),
                            "v": _epoch()}, separators=(",", ":")).encode())
    sig = _b64(hmac.new(_cookie_key(), body.encode(), hashlib.sha256).digest())
    return f"{body}.{sig}"


def read_token(token: Optional[str], *, now: Optional[float] = None) -> Optional[dict]:
    if not token or "." not in token:
        return None
    body, sig = token.rsplit(".", 1)
    good = _b64(hmac.new(_cookie_key(), body.encode(), hashlib.sha256).digest())
    if not hmac.compare_digest(sig, good):
        return None
    try:
        data = json.loads(_unb64(body))
    except Exception:
        return None
    if int(data.get("exp", 0)) < (now or time.time()):
        return None
    if data.get("u") != _panel_user() or data.get("v") != _epoch():
        return None
    return data


def _panel_user() -> str:
    return (os.environ.get("FYONA_ADMIN_PANEL_USER") or "").strip()


def _panel_hash() -> str:
    return (os.environ.get("FYONA_ADMIN_PANEL_HASH") or "").strip()


def _epoch() -> str:
    # Changing the password signs every browser out (the hash is the epoch).
    return hashlib.sha256(_panel_hash().encode()).hexdigest()[:12]


def _client_ip(request: Request) -> str:
    return (request.client.host if request.client else "") or "?"


def _set_cookie(resp: Response, token: str) -> None:
    resp.set_cookie(COOKIE, token, max_age=SESSION_DAYS * 86400, path=PREFIX,
                    httponly=True, secure=True, samesite="strict")


def _session(request: Request) -> Optional[dict]:
    return read_token(request.cookies.get(COOKIE))


def _locked_for(ip: str, now: float) -> int:
    until = _locked.get(ip, 0)
    return int(until - now) if until > now else 0


def _note_fail(ip: str, now: float) -> None:
    lst = [t for t in _fails.get(ip, []) if now - t < _FAIL_WINDOW] + [now]
    _fails[ip] = lst
    if len(lst) >= _MAX_FAILS:
        _locked[ip] = now + _LOCK_SECONDS
        _fails[ip] = []


async def _shared_locked_for(ip: str, now: float) -> int:
    """The lock is shared by every server process (Redis); this process's
    own memory is the fallback when Redis is unreachable."""
    try:
        from app.core.redis import get_redis
        ttl = await (await get_redis()).ttl(f"fyona:admin-panel:lock:{ip}")
        if ttl and ttl > 0:
            return int(ttl)
    except Exception:
        pass
    return _locked_for(ip, now)


async def _shared_note_fail(ip: str, now: float) -> None:
    _note_fail(ip, now)
    try:
        from app.core.redis import get_redis
        r = await get_redis()
        key = f"fyona:admin-panel:fails:{ip}"
        n = await r.incr(key)
        if n == 1:
            await r.expire(key, int(_FAIL_WINDOW))
        if n >= _MAX_FAILS:
            await r.set(f"fyona:admin-panel:lock:{ip}", "1", ex=int(_LOCK_SECONDS))
            await r.delete(key)
    except Exception:
        pass


async def _shared_clear_fails(ip: str) -> None:
    _fails.pop(ip, None)
    try:
        from app.core.redis import get_redis
        await (await get_redis()).delete(f"fyona:admin-panel:fails:{ip}")
    except Exception:
        pass


async def _ensure_admin_identity(app_settings) -> None:
    """The in-process master key resolves to one platform-admin user."""
    from sqlalchemy import select

    from app.core.database import async_session_factory
    from app.domain.entities.auth_entities import Organization, User

    async with async_session_factory() as db:
        user = (await db.execute(
            select(User).where(User.is_platform_admin.is_(True)).order_by(User.created_at)
        )).scalars().first()
        if user is None:
            org = Organization(name="FYONA Platform Admin", slug=f"fyona-platform-admin-{secrets.token_hex(4)}")
            db.add(org)
            await db.flush()
            user = User(organization_id=org.id, full_name="FYONA Admin",
                        email="platform-admin@fyona.local", role="admin",
                        is_platform_admin=True, email_verified=True, status="active",
                        auth_provider="internal")
            db.add(user)
            await db.commit()
        app_settings.ADMIN_MASTER_EMAIL = user.email


def mount_admin_web(app: FastAPI) -> None:
    from app.core.config import settings

    if not (_panel_user() and _panel_hash()):
        return
    # Per-boot key: lives only in this process's memory.
    settings.ADMIN_MASTER_KEY = secrets.token_urlsafe(48)

    def _no_store(resp: Response) -> Response:
        resp.headers["Cache-Control"] = "no-store"
        resp.headers["X-Frame-Options"] = "DENY"
        resp.headers["Content-Security-Policy"] = (
            "default-src 'self'; img-src 'self' data: blob: https:; media-src 'self' blob: https:; "
            "style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; "
            "font-src 'self' data:; connect-src 'self'; frame-ancestors 'none'")
        return resp

    @app.get(PREFIX, include_in_schema=False)
    async def _root():
        return RedirectResponse(PREFIX + "/", status_code=308)

    _stamp_cache: dict = {}

    def _stamped_index() -> str:
        """index.html with ?v=<content hash> on every local asset, so a phone
        that cached yesterday's CSS/JS (max-age 1 day) fetches the new ones
        right after a deploy instead of showing an unstyled page."""
        html = (STATIC / "index.html").read_text(encoding="utf-8")

        def stamp(m):
            rel = m.group(2)
            f = STATIC / rel
            try:
                st = f.stat()
                key = (rel, st.st_mtime_ns, st.st_size)
                v = _stamp_cache.get(key)
                if v is None:
                    v = hashlib.sha256(f.read_bytes()).hexdigest()[:10]
                    _stamp_cache[key] = v
            except OSError:
                return m.group(0)
            return f'{m.group(1)}{rel}?v={v}"'

        return re.sub(r'((?:href|src)=")(assets/[^"?#]+)"', stamp, html)

    @app.get(PREFIX + "/", include_in_schema=False)
    async def _index():
        return _no_store(Response(_stamped_index(), media_type="text/html; charset=utf-8"))

    @app.get(PREFIX + "/assets/{path:path}", include_in_schema=False)
    async def _asset(path: str):
        target = (STATIC / "assets" / path).resolve()
        if not str(target).startswith(str((STATIC / "assets").resolve())) or not target.is_file():
            return JSONResponse({"detail": "Not found"}, status_code=404)
        resp = FileResponse(target)
        resp.headers["Cache-Control"] = "public, max-age=86400"
        return resp

    @app.get(PREFIX + "/session", include_in_schema=False)
    async def _whoami(request: Request):
        data = _session(request)
        if not data:
            return JSONResponse({"signed_in": False}, status_code=401)
        resp = JSONResponse({"signed_in": True, "user": data["u"]})
        if time.time() - data.get("iat", 0) > RENEW_AFTER:
            _set_cookie(resp, make_token(data["u"]))
        return resp

    @app.post(PREFIX + "/session", include_in_schema=False)
    async def _login(request: Request):
        ip, now = _client_ip(request), time.time()
        wait = await _shared_locked_for(ip, now)
        if wait:
            return JSONResponse({"detail": f"محاولات كثيرة — حاول بعد {max(wait // 60, 1)} دقيقة"},
                                status_code=429)
        try:
            body = await request.json()
        except Exception:
            body = {}
        user = str(body.get("username") or "").strip()
        pw = str(body.get("password") or "")
        ok_user = hmac.compare_digest(user.lower(), _panel_user().lower())
        if not (ok_user and check_password(pw, _panel_hash())):
            await _shared_note_fail(ip, now)
            return JSONResponse({"detail": "اسم المستخدم أو كلمة المرور غير صحيحة"}, status_code=401)
        await _shared_clear_fails(ip)
        resp = JSONResponse({"signed_in": True, "user": _panel_user()})
        _set_cookie(resp, make_token(_panel_user()))
        return resp

    @app.delete(PREFIX + "/session", include_in_schema=False)
    async def _logout():
        resp = JSONResponse({"signed_in": False})
        resp.delete_cookie(COOKIE, path=PREFIX)
        return resp

    @app.api_route(PREFIX + "/api/{path:path}", methods=["GET", "POST", "PUT", "PATCH", "DELETE"],
                   include_in_schema=False)
    async def _bridge(path: str, request: Request):
        if not _session(request):
            return JSONResponse({"detail": "انتهت الجلسة — سجّل الدخول"}, status_code=401)
        if not _identity["ready"]:
            await _ensure_admin_identity(settings)
            _identity["ready"] = True
        # Same-origin guard for writes (cookie is SameSite=Strict as well).
        if request.method != "GET":
            origin = request.headers.get("origin")
            host = request.headers.get("host")
            if origin and host and origin.split("://", 1)[-1] != host:
                return JSONResponse({"detail": "Forbidden"}, status_code=403)
        if path == "__file__":
            # Uploaded files (proofs, banner media) through the signed-in panel.
            from urllib.parse import unquote, urlsplit
            raw = request.query_params.get("u", "")
            parts = urlsplit(raw)
            target = unquote(parts.path)
            if (parts.scheme or parts.netloc or parts.query or not target.startswith("/uploads/")
                    or "\\" in target or any(p in ("", ".", "..") for p in target[9:].split("/"))):
                return JSONResponse({"detail": "مسار الملف غير صالح"}, status_code=400)
            resp = await _call_inside(app, request, target, query="", method="GET", keep_body=False)
            resp.headers["Cache-Control"] = "private, max-age=600"
            return resp
        return await _call_inside(app, request, "/api/v1/" + path.lstrip("/"))


async def _call_inside(app: FastAPI, request: Request, path: str, *, query: Optional[str] = None,
                       method: Optional[str] = None, keep_body: bool = True) -> Response:
    """Run the request through the same ASGI app, flagged as internal."""
    from app.core.config import settings

    body = await request.body() if keep_body else b""
    headers = [(k.encode().lower(), v.encode()) for k, v in request.headers.items()
               if k.lower() not in ("cookie", "authorization", "x-admin-master-key", "host",
                                    "content-length", "x-forwarded-for")]
    headers += [(b"host", (request.headers.get("host") or "127.0.0.1").encode()),
                (b"x-admin-master-key", settings.ADMIN_MASTER_KEY.encode()),
                (b"content-length", str(len(body)).encode())]
    scope = {
        "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1",
        "method": method or request.method, "scheme": "http", "path": path,
        "raw_path": path.encode(), "root_path": "",
        "query_string": (request.url.query if query is None else query).encode(), "headers": headers,
        "client": (_client_ip(request), 0), "server": ("127.0.0.1", 80),
        "fyona_admin_internal": True,
    }
    sent = False

    async def receive():
        nonlocal sent
        if not sent:
            sent = True
            return {"type": "http.request", "body": body, "more_body": False}
        return {"type": "http.disconnect"}

    status, out_headers, chunks = 500, [], []

    async def send(message):
        nonlocal status, out_headers
        if message["type"] == "http.response.start":
            status = message["status"]
            out_headers = message.get("headers", [])
        elif message["type"] == "http.response.body":
            chunks.append(message.get("body", b""))

    await app(scope, receive, send)
    keep = {}
    for k, v in out_headers:
        name = k.decode().lower()
        if name in ("content-type", "content-disposition", "content-range", "accept-ranges"):
            keep[name] = v.decode()
    resp = Response(content=b"".join(chunks), status_code=status, headers=keep)
    resp.headers["Cache-Control"] = "no-store"
    return resp
