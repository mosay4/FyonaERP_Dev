"""Storage API (Cloudflare R2 presigned URLs): tenant isolation, owner-only
Business backups, chat participation, limits — plus a REAL R2 round trip when
the server has R2 keys (skipped otherwise; never in CI logs)."""

import hashlib
import os
from urllib.parse import urlparse
from uuid import uuid4

import httpx
import pytest
from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient

from app.api import deps
from app.api.v1 import storage
from app.core import r2
from app.core.database import get_db

FAKE = r2.R2Config("acct", "AKID", "SECRET", "bucket")
SHA = hashlib.sha256(b"x").hexdigest()


def _app(user, org=None, *, owner=True, chat_ok=True, heads=None, monkeypatch=None):
    app = FastAPI()
    app.include_router(storage.router, prefix="/api/v1")
    app.dependency_overrides[deps.get_current_user_uuid] = lambda: user
    app.dependency_overrides[get_db] = lambda: None
    if org is not None:
        app.dependency_overrides[deps.get_current_org_id] = lambda: str(org)

    async def fake_owner(db, user_id, org_id):
        if not owner:
            raise HTTPException(403, detail="owner only")

    async def fake_chat(db, user_id, link_id):
        if not chat_ok:
            raise ValueError("not a participant")

    async def fake_head(cfg, key):
        return (heads or {}).get(key)

    monkeypatch.setattr(storage, "_cfg", lambda: FAKE)
    monkeypatch.setattr(r2, "head", fake_head)
    from app.domain.services import branch_service, chat_service
    monkeypatch.setattr(branch_service, "require_owner", fake_owner)
    monkeypatch.setattr(chat_service, "conversation_info", fake_chat)
    return TestClient(app)


def _path(url):
    return urlparse(url).path


def test_personal_media_goes_to_the_callers_own_space(monkeypatch):
    user = uuid4()
    c = _app(user, monkeypatch=monkeypatch)
    r = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 10, "content_type": "image/jpeg"})
    assert r.status_code == 200, r.text
    d = r.json()["data"]
    assert _path(d["url"]) == f"/bucket/t/u_{user.hex}/m/{SHA}"
    assert d["headers"] == {"content-type": "image/jpeg", "content-length": "10"}
    assert "X-Amz-Signature=" in d["url"] and "X-Amz-Expires=600" in d["url"]


def test_existing_media_is_not_uploaded_twice(monkeypatch):
    user = uuid4()
    key = f"t/u_{user.hex}/m/{SHA}"
    c = _app(user, heads={key: 10}, monkeypatch=monkeypatch)
    r = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 10, "content_type": "image/png"})
    assert r.json()["data"] == {"exists": True, "key_ref": SHA}


def test_chat_needs_participation(monkeypatch):
    link = uuid4()
    ok = _app(uuid4(), chat_ok=True, monkeypatch=monkeypatch).post("/api/v1/storage/upload-url", json={
        "section": "chat", "link_id": str(link), "area": "m", "sha256": SHA, "size": 5,
        "content_type": "audio/m4a"})
    assert _path(ok.json()["data"]["url"]) == f"/bucket/t/c_{link.hex}/m/{SHA}"
    denied = _app(uuid4(), chat_ok=False, monkeypatch=monkeypatch).post("/api/v1/storage/upload-url", json={
        "section": "chat", "link_id": str(link), "area": "m", "sha256": SHA, "size": 5})
    assert denied.status_code == 403
    # Chat has no backup area.
    bad = _app(uuid4(), monkeypatch=monkeypatch).post("/api/v1/storage/upload-url", json={
        "section": "chat", "link_id": str(link), "area": "b", "backup_id": "abcdefgh1",
        "part": "p0001", "size": 5})
    assert bad.status_code == 422


def test_business_scope_comes_from_the_token_not_the_request(monkeypatch):
    org = uuid4()
    c = _app(uuid4(), org, monkeypatch=monkeypatch)
    r = c.post("/api/v1/business-storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 9, "content_type": "image/webp",
        "org_id": str(uuid4()), "tenant": "o_someone_else"})
    assert _path(r.json()["data"]["url"]) == f"/bucket/t/o_{org.hex}/m/{SHA}"


def test_business_backups_are_owner_only(monkeypatch):
    org = uuid4()
    body = {"area": "b", "backup_id": "bk-2026-11-26-a1", "part": "p00001.enc", "size": 1000}
    emp = _app(uuid4(), org, owner=False, monkeypatch=monkeypatch)
    assert emp.post("/api/v1/business-storage/upload-url", json=body).status_code == 403
    # An employee may still upload product images (media area).
    assert emp.post("/api/v1/business-storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 9, "content_type": "image/jpeg"}).status_code == 200
    own = _app(uuid4(), org, owner=True, monkeypatch=monkeypatch)
    r = own.post("/api/v1/business-storage/upload-url", json=body)
    assert _path(r.json()["data"]["url"]) == f"/bucket/t/o_{org.hex}/b/bk-2026-11-26-a1/p00001.enc"


@pytest.mark.parametrize("body", [
    {"area": "m", "sha256": "../../etc/passwd", "size": 1},
    {"area": "m", "sha256": "A" * 64, "size": 1},
    {"area": "b", "backup_id": "../x", "part": "p", "size": 1},
    {"area": "b", "backup_id": "abcdefgh", "part": "../manifest", "size": 1},
])
def test_refs_are_validated(monkeypatch, body):
    assert _app(uuid4(), monkeypatch=monkeypatch).post("/api/v1/storage/upload-url", json=body).status_code == 422


def test_limits(monkeypatch):
    c = _app(uuid4(), monkeypatch=monkeypatch)
    too_big = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 26 * 1024 * 1024, "content_type": "image/jpeg"})
    assert too_big.status_code == 413
    video = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": SHA, "size": 26 * 1024 * 1024, "content_type": "video/mp4"})
    assert video.status_code == 200


def test_commit_checks_the_stored_size(monkeypatch):
    user = uuid4()
    key = f"t/u_{user.hex}/m/{SHA}"
    c = _app(user, heads={key: 7}, monkeypatch=monkeypatch)
    ok = c.post("/api/v1/storage/commit", json={"area": "m", "sha256": SHA, "size": 7})
    assert ok.status_code == 200
    short = c.post("/api/v1/storage/commit", json={"area": "m", "sha256": SHA, "size": 8})
    assert short.status_code == 409


def test_presign_is_deterministic_and_signs_headers():
    import datetime as dt
    now = dt.datetime(2026, 11, 26, 12, 0, tzinfo=dt.timezone.utc)
    a = r2.presign(FAKE, "PUT", "t/u_x/m/" + SHA, headers={"content-length": "5"}, now=now)
    b = r2.presign(FAKE, "PUT", "t/u_x/m/" + SHA, headers={"content-length": "5"}, now=now)
    c = r2.presign(FAKE, "PUT", "t/u_x/m/" + SHA, headers={"content-length": "6"}, now=now)
    assert a == b and a != c
    assert "X-Amz-SignedHeaders=content-length%3Bhost" in a
    with pytest.raises(ValueError):
        r2.presign(FAKE, "GET", "/etc/passwd")


# ── Real Cloudflare R2 (only where the server holds the keys) ───────────────

_REAL = all(os.environ.get(k) for k in
            ("CLOUDFLARE_ACCOUNT_ID", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY", "R2_BUCKET"))


@pytest.mark.skipif(not _REAL, reason="no R2 keys in this environment")
def test_real_r2_round_trip_through_the_api(monkeypatch):
    user = uuid4()
    app = FastAPI()
    app.include_router(storage.router, prefix="/api/v1")
    app.dependency_overrides[deps.get_current_user_uuid] = lambda: user
    app.dependency_overrides[get_db] = lambda: None
    c = TestClient(app)
    data = os.urandom(64 * 1024)
    sha = hashlib.sha256(data).hexdigest()
    up = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": sha, "size": len(data), "content_type": "image/jpeg"}).json()["data"]
    assert up["exists"] is False
    assert httpx.put(up["url"], content=data, headers=up["headers"], timeout=30).status_code == 200
    assert c.post("/api/v1/storage/commit", json={"area": "m", "sha256": sha, "size": len(data)}).status_code == 200
    again = c.post("/api/v1/storage/upload-url", json={
        "area": "m", "sha256": sha, "size": len(data), "content_type": "image/jpeg"}).json()["data"]
    assert again["exists"] is True
    dl = c.post("/api/v1/storage/download-url", json={"area": "m", "sha256": sha}).json()["data"]
    got = httpx.get(dl["url"], timeout=30)
    assert got.status_code == 200 and hashlib.sha256(got.content).hexdigest() == sha
    # Another user's space is never reachable with these URLs.
    assert f"/u_{user.hex}/" in urlparse(dl["url"]).path
    import asyncio
    asyncio.run(r2.delete(r2.R2Config.from_env(), f"t/u_{user.hex}/m/{sha}"))


def test_backup_list_follows_every_page(monkeypatch):
    """A business backup with thousands of parts (product pictures): the
    size and the set itself come from every listing page, not the first 1000."""
    import asyncio

    keys = [f"t/o/b/bk-20261128-170200-aaaaaa/m-{i:05d}" for i in range(2499)]
    keys.append("t/o/b/bk-20261128-170200-aaaaaa/manifest.enc")
    pages = [keys[i:i + 1000] for i in range(0, len(keys), 1000)]

    class _R:
        def __init__(self, text):
            self.text = text

        def raise_for_status(self):
            pass

    async def fake_request(cfg, method, key, q=None, **kw):
        n = int(q.get("continuation-token", "0"))
        body = "".join(f"<Contents><Key>{k}</Key><LastModified>2026-11-28T17:0{n}:00.000Z</LastModified>"
                       f"<Size>1000</Size></Contents>" for k in pages[n])
        more = n + 1 < len(pages)
        tail = f"<IsTruncated>{'true' if more else 'false'}</IsTruncated>"
        if more:
            tail += f"<NextContinuationToken>{n + 1}</NextContinuationToken>"
        return _R(f"<ListBucketResult>{body}{tail}</ListBucketResult>")

    monkeypatch.setattr(r2, "_request", fake_request)
    monkeypatch.setattr(storage, "_cfg", lambda: FAKE)
    out = asyncio.run(storage._list_backups("o"))["data"]["backups"]
    assert len(out) == 1
    assert out[0]["parts"] == 2500 and out[0]["bytes"] == 2_500_000
    assert out[0]["complete"] is True
    assert out[0]["updated"] == "2026-11-28T17:02:00.000Z"


def test_backup_parts_in_one_request(monkeypatch):
    """Many backup parts get their links in one request (same order), and
    only backup parts (never media) go through it."""
    org = uuid4()
    c = _app(uuid4(), org, monkeypatch=monkeypatch)
    items = [{"area": "b", "backup_id": "bk-20261128-000000-aaaaaa", "part": f"m-{i:03d}", "size": 10}
             for i in range(150)]
    r = c.post("/api/v1/business-storage/upload-urls", json={"items": items})
    assert r.status_code == 200, r.text
    urls = [x["url"] for x in r.json()["data"]["items"]]
    assert len(urls) == 150 and all(f"m-{i:03d}" in u for i, u in enumerate(urls))
    d = c.post("/api/v1/business-storage/download-urls", json={"items": [{"area": "b", "backup_id": "bk-20261128-000000-aaaaaa", "part": "s.fybk"}]})
    assert d.status_code == 200 and "s.fybk" in d.json()["data"]["items"][0]["url"]
    bad = c.post("/api/v1/business-storage/upload-urls", json={"items": [{"area": "m", "sha256": SHA, "size": 1}]})
    assert bad.status_code == 422
    too_many = c.post("/api/v1/business-storage/upload-urls", json={"items": items + items})
    assert too_many.status_code == 422


def test_parts_copied_inside_storage_and_media_status(monkeypatch):
    """A new backup takes the pictures an earlier one already stored by a
    copy inside the storage (no upload); a backup says when every picture
    is there (media.done)."""
    import asyncio
    org = uuid4()
    c = _app(uuid4(), org, monkeypatch=monkeypatch)
    copies = []

    async def fake_copy(cfg, src, dst):
        if dst.endswith("m-bad"):
            raise RuntimeError("no source")
        copies.append((src, dst))

    monkeypatch.setattr(r2, "copy", fake_copy)
    r = c.post("/api/v1/business-storage/copy-parts", json={
        "from_backup": "bk-20261128-000000-aaaaaa", "to_backup": "bk-20261129-000000-bbbbbb",
        "parts": ["m-one", "m-two", "m-bad"]})
    assert r.status_code == 200, r.text
    assert r.json()["data"]["copied"] == ["m-one", "m-two"]
    assert all("/b/bk-20261128-000000-aaaaaa/" in s and "/b/bk-20261129-000000-bbbbbb/" in d for s, d in copies)
    bad = c.post("/api/v1/business-storage/copy-parts", json={
        "from_backup": "../x", "to_backup": "bk-20261129-000000-bbbbbb", "parts": ["m-one"]})
    assert bad.status_code == 422 or bad.json()["data"]["copied"] == []

    async def fake_list(cfg, prefix, limit=1_000_000):
        return [(f"{prefix}bk-1/manifest.enc", 10, "2026-11-29T00:00:00Z"),
                (f"{prefix}bk-1/m-x", 5, "2026-11-29T00:00:00Z"),
                (f"{prefix}bk-2/manifest.enc", 10, "2026-11-29T00:00:00Z"),
                (f"{prefix}bk-2/media.done", 1, "2026-11-29T00:01:00Z")]

    monkeypatch.setattr(r2, "list_objects", fake_list)
    out = {b["backup_id"]: b for b in asyncio.run(storage._list_backups("o"))["data"]["backups"]}
    assert out["bk-1"]["complete"] and not out["bk-1"]["media_complete"]
    assert out["bk-2"]["complete"] and out["bk-2"]["media_complete"]


# ── Relay (owner 08-12) ────────────────────────────────────────────────────

def _relay_app(monkeypatch):
    monkeypatch.setattr(storage, "_cfg", lambda: FAKE)
    app = FastAPI()
    app.include_router(storage.router, prefix="/api/v1")
    app.dependency_overrides[deps.get_current_user_uuid] = lambda: uuid4()
    return TestClient(app)


@pytest.mark.parametrize("url", [
    "",
    "http://acct.r2.cloudflarestorage.com/bucket/t/u_x/m/a?X-Amz-Signature=s&X-Amz-Expires=1",
    "https://evil.example/bucket/t/u_x/m/a?X-Amz-Signature=s&X-Amz-Expires=1",
    "https://acct.r2.cloudflarestorage.com/other/t/u_x/m/a?X-Amz-Signature=s&X-Amz-Expires=1",
    "https://acct.r2.cloudflarestorage.com/bucket/x/a?X-Amz-Signature=s&X-Amz-Expires=1",
    "https://acct.r2.cloudflarestorage.com/bucket/t/../a?X-Amz-Signature=s&X-Amz-Expires=1",
    "https://acct.r2.cloudflarestorage.com/bucket/t/u_x/m/a",
    "https://acct.r2.cloudflarestorage.com:8443/bucket/t/u_x/m/a?X-Amz-Signature=s&X-Amz-Expires=1",
])
def test_relay_refuses_anything_but_our_signed_r2_urls(monkeypatch, url):
    client = _relay_app(monkeypatch)
    assert client.get("/api/v1/storage/relay", headers={"x-relay-url": url}).status_code == 400
    assert client.put("/api/v1/storage/relay", content=b"abc",
                      headers={"x-relay-url": url}).status_code == 400


def test_relay_upload_streams_the_signed_request(monkeypatch):
    client = _relay_app(monkeypatch)
    sent = {}

    class FakeClient:
        def __init__(self, *a, **k):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *a):
            return False

        async def put(self, url, content, headers):
            body = b"".join([c async for c in content])
            sent.update(url=url, body=body, headers=headers)
            return httpx.Response(200)

    monkeypatch.setattr(storage, "_relay_client", lambda t: FakeClient())
    url = r2.presign(FAKE, "PUT", f"t/u_{uuid4().hex}/m/{SHA}", expires=600,
                     headers={"content-type": "video/mp4", "content-length": "3"})
    r = client.put("/api/v1/storage/relay", content=b"abc",
                   headers={"x-relay-url": url, "content-type": "video/mp4"})
    assert r.status_code == 200, r.text
    assert r.json()["data"]["stored"] == 3
    assert sent == {"url": url, "body": b"abc",
                    "headers": {"content-type": "video/mp4", "content-length": "3"}}


def test_relay_upload_answers_502_when_storage_drops_the_connection(monkeypatch):
    """Admin monitor 10-12: a connection cut by the storage side was a 500."""
    client = _relay_app(monkeypatch)

    class FakeClient:
        async def __aenter__(self):
            return self

        async def __aexit__(self, *a):
            return False

        async def put(self, url, content, headers):
            raise httpx.ReadError("cut")

    monkeypatch.setattr(storage, "_relay_client", lambda t: FakeClient())
    url = r2.presign(FAKE, "PUT", f"t/u_{uuid4().hex}/m/{SHA}", expires=600,
                     headers={"content-type": "video/mp4", "content-length": "3"})
    r = client.put("/api/v1/storage/relay", content=b"abc",
                   headers={"x-relay-url": url, "content-type": "video/mp4"})
    assert r.status_code == 502, r.text
    assert r.json()["detail"]["code"] == "storage_unreachable"
