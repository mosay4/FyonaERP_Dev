"""Public legal pages (privacy policy). Static, no data, no cookies."""
from pathlib import Path

from fastapi import APIRouter
from fastapi.responses import HTMLResponse

router = APIRouter(tags=["Legal"])
_DIR = Path(__file__).resolve().parents[2] / "static" / "legal"


@router.get("/legal/privacy", response_class=HTMLResponse, include_in_schema=False)
async def privacy() -> HTMLResponse:
    return HTMLResponse((_DIR / "privacy.html").read_text(encoding="utf-8"),
                        headers={"Cache-Control": "public, max-age=3600"})
