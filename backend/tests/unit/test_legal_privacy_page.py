"""Privacy page (owner 05-12 redesign): served with a policy that allows
exactly its own inline style/script by hash, nothing else."""
import base64
import hashlib
import re

from httpx import ASGITransport, AsyncClient

from app.main import app


async def test_privacy_page_csp_pins_inline_code():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://127.0.0.1") as c:
        r = await c.get("/api/v1/legal/privacy")
    assert r.status_code == 200
    html = r.text
    csp = r.headers["content-security-policy"]
    assert "unsafe-inline" not in csp and "default-src 'none'" in csp
    for tag in ("style", "script"):
        body = re.search(rf"<{tag}>(.*?)</{tag}>", html, flags=re.S).group(1)
        h = base64.b64encode(hashlib.sha256(body.encode()).digest()).decode()
        assert f"'sha256-{h}'" in csp
    assert "سياسة الخصوصية" in html and "Privacy Policy" in html
    assert "DeepSeek" in html


async def test_other_api_paths_keep_strict_policy():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://127.0.0.1") as c:
        r = await c.get("/api/v1/legal/missing")
    assert "style-src 'self'" in r.headers["content-security-policy"]
