"""Public legal pages (privacy policy). Static, no data, no cookies."""
import base64
import hashlib
import re
from pathlib import Path

from fastapi import APIRouter
from fastapi.responses import HTMLResponse

router = APIRouter(tags=["Legal"])
_DIR = Path(__file__).resolve().parents[2] / "static" / "legal"


def _csp_for(html: str) -> str:
    """Strict policy that allows exactly this page's own inline style and
    script (by hash) — the API-wide policy forbids inline code, which left
    the page unstyled."""
    def hashes(tag: str) -> str:
        out = []
        for body in re.findall(rf"<{tag}>(.*?)</{tag}>", html, flags=re.S):
            digest = hashlib.sha256(body.encode("utf-8")).digest()
            out.append(f"'sha256-{base64.b64encode(digest).decode()}'")
        return " ".join(out) or "'none'"

    return ("default-src 'none'; "
            f"style-src {hashes('style')}; "
            f"script-src {hashes('script')}; "
            "img-src 'self' data:; base-uri 'none'; form-action 'none'; "
            "frame-ancestors 'none'")


@router.get("/legal/privacy", response_class=HTMLResponse, include_in_schema=False)
async def privacy() -> HTMLResponse:
    html = (_DIR / "privacy.html").read_text(encoding="utf-8")
    return HTMLResponse(html, headers={"Cache-Control": "public, max-age=3600",
                                       "Content-Security-Policy": _csp_for(html)})
