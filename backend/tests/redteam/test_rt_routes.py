"""Every route, attacked: no login, a stranger's login, someone else's branch
token, and hostile bodies. The server must answer with a refusal or a clean
validation error — never crash (5xx), never hang, never leak internals, and
never serve a protected route to someone who is not logged in."""
from __future__ import annotations

import asyncio
import re
from uuid import uuid4

import pytest
from fastapi.routing import APIRoute

from .conftest import API, finding, FINDINGS

pytestmark = pytest.mark.asyncio

# Routes that are public BY DESIGN (anonymous 2xx is correct). Each entry is
# a regular expression over "METHOD path"; keep it short and justified.
PUBLIC = [
    r"GET /api/v1",                               # name + version only
    r"GET /api/v1/health.*",                      # load balancer / monitor
    r"GET /api/v1/sync/health",                   # server time for offline sync
    r"(GET|HEAD) /api/v1/version.*",
    r"(GET|POST) /api/v1/webhooks/.*",            # signed / token-in-path callbacks
    r"POST /api/v1/auth2?/(login|register|signup|refresh|logout|otp/.*|password/.*|forgot.*|reset.*|account/.*|device/nonce|recover.*|start|check.*|verify.*).*",
    r"(GET|POST) /api/v1/auth2?/(countries|config|policy|phone.*|availability.*|captcha.*).*",
    r"GET /api/v1/(plans|subscription/plans|public/.*|legal/.*|app/.*|updates/.*|update.*|countries.*|currencies.*|exchange-rates.*|personal/exchange-rates.*|banners.*|controls.*)",
    r"GET /api/v1/storage/public/.*",
]
PUBLIC_RE = [re.compile(p + r"$") for p in PUBLIC]

HOSTILE_STRINGS = [
    "' OR '1'='1", "\"; DROP TABLE users; --", "../../../../etc/passwd", "<script>alert(1)</script>",
    "${jndi:ldap://x/a}", "{{7*7}}", "\u0000", "٠١٢٣٤٥٦٧٨٩", "A" * 20000, "🙂" * 500,
]
HOSTILE_VALUES = [None, -1, -10**18, 10**30, 1e308, float("nan") if False else "NaN", True, [], {}, [{"a": 1}] * 50]

SKIP_PATHS = (
    # Streams / long polls / uploads of real files: covered by their own tests.
    "/ws", "/stream", "/events", "/sse",
)


def _routes():
    from app.main import app
    out = []
    for r in app.routes:
        if not isinstance(r, APIRoute) or not r.path.startswith(API):
            continue
        if any(s in r.path for s in SKIP_PATHS):
            continue
        for m in sorted(r.methods - {"HEAD", "OPTIONS"}):
            out.append((m, r.path, r))
    return out


def _fill(path: str, value: str | None = None) -> str:
    def sub(match):
        name = match.group(1)
        if value is not None:
            return value
        if name.endswith(("id", "key")) or name in ("kind",):
            return str(uuid4()) if name != "kind" else "customer"
        return "x"
    return re.sub(r"\{([^}:]+)(?::[^}]+)?\}", sub, path)


async def _call(http, method, url, **kw):
    try:
        return await asyncio.wait_for(http.request(method, url, **kw), timeout=25)
    except asyncio.TimeoutError:
        return None


def _leaks(text: str) -> str | None:
    for marker in ("Traceback (most recent call last)", "sqlalchemy.exc", "asyncpg.exceptions",
                   "psycopg", "File \"/", "JWT_SECRET", "SECRET_KEY", "BEGIN PRIVATE KEY",
                   "postgresql+asyncpg://"):
        if marker in text:
            return marker
    return None


def _check(res, where, persona, expect_refusal):
    if res is None:
        finding("hang", "high", where, f"{persona}: no answer in 25 s")
        return
    body = res.text[:4000]
    leak = _leaks(body)
    if leak:
        finding("leak", "high", where, f"{persona}: response exposes «{leak}»: {body[:300]}")
    if res.status_code == 503 and ("/health" in where or "storage_unavailable" in body):
        pass  # «degraded» health / no cloud storage configured in the lab: by design
    elif res.status_code >= 500:
        finding("crash", "high", where, f"{persona}: HTTP {res.status_code}: {body[:300]}")
    elif expect_refusal and 200 <= res.status_code < 300:
        finding("auth_bypass", "critical", where, f"{persona}: HTTP {res.status_code} without the right: {body[:300]}")


async def test_anonymous_gets_nothing_protected(world):
    http = world["http"]
    for method, path, _ in _routes():
        public = any(p.match(f"{method} {path}") for p in PUBLIC_RE)
        url = _fill(path)
        res = await _call(http, method, url, json={} if method in ("POST", "PUT", "PATCH") else None)
        _check(res, f"{method} {path}", "anonymous", expect_refusal=not public)


async def test_forged_and_foreign_credentials(world):
    """A token signed with another key, an algorithm «none» token, and the
    merchant's own branch token presented by a rival merchant."""
    from app.core.jwt_compat import jwt
    http, p = world["http"], world["p"]
    claims = {"sub": str(p["merchant"].user_id), "org": str(p["merchant"].org_id),
              "role": "owner", "type": "access", "exp": 4102444800}
    forged = jwt.encode(claims, "not-the-server-key-not-the-server-key", algorithm="HS256")
    header = "eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0"
    import base64, json
    body = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    none_alg = f"{header}.{body}."
    stolen_scope = {"Authorization": p["rival"].headers()["Authorization"],
                    "X-Branch-Token": p["merchant"].branch_token}
    attempts = {
        "forged-key": {"Authorization": f"Bearer {forged}"},
        "alg-none": {"Authorization": f"Bearer {none_alg}"},
        "rival+merchant-branch": stolen_scope,
    }
    for method, path, _ in _routes():
        if method != "GET" or any(pr.match(f"{method} {path}") for pr in PUBLIC_RE):
            continue
        url = _fill(path)
        for name, headers in attempts.items():
            res = await _call(http, method, url, headers=headers)
            if name == "rival+merchant-branch":
                # The rival is a real user: own-account routes may answer 2xx,
                # but never with the merchant's company data.
                if res is not None and res.status_code < 300 and str(world["ids"]["merchant_org"]) in res.text:
                    finding("tenant_leak", "critical", f"{method} {path}",
                            f"rival + merchant branch token saw merchant data: {res.text[:300]}")
                _check(res, f"{method} {path}", name, expect_refusal=False)
            else:
                _check(res, f"{method} {path}", name, expect_refusal=True)


@pytest.mark.parametrize("who", ["merchant", "worker", "trusted"])
async def test_hostile_bodies_never_crash(world, who):
    """The merchant and both employees (their guards read bodies too) send
    garbage everywhere."""
    http, merchant = world["http"], world["p"][who]
    for method, path, route in _routes():
        if method not in ("POST", "PUT", "PATCH"):
            continue
        if "/reset-all" in path or path.endswith("/logout") or "/delete-account" in path:
            continue  # destructive for the rest of the run; attacked in test_rt_privilege
        fields = []
        body_field = getattr(route, "body_field", None)
        model = getattr(getattr(body_field, "type_", None), "model_fields", None) if body_field else None
        if isinstance(model, dict):
            fields = list(model)
        bodies = [
            "not json at all",
            [1, 2, 3],
            {f: HOSTILE_STRINGS[i % len(HOSTILE_STRINGS)] for i, f in enumerate(fields)} or {"x": HOSTILE_STRINGS[0]},
            {f: HOSTILE_VALUES[i % len(HOSTILE_VALUES)] for i, f in enumerate(fields)} or {"x": None},
        ]
        for value in (str(uuid4()), "1' OR '1'='1", "-1"):
            url = _fill(path, value if "{" in path else None)
            for b in bodies:
                kw = {"content": b, "headers": {**merchant.headers(), "Content-Type": "application/json"}} \
                    if isinstance(b, str) else {"json": b, "headers": merchant.headers()}
                res = await _call(http, method, url, **kw)
                _check(res, f"{method} {path}", f"{who}+hostile-body", expect_refusal=False)
            if "{" not in path:
                break


def test_every_route_is_attacked():
    assert len(_routes()) > 300, "the crawler lost the route table"


async def test_report_is_clean():
    """Runs last in this module: every finding above fails the red team."""
    if FINDINGS:
        lines = "\n".join(f"[{f['severity']}] {f['kind']} {f['where']}: {f['detail'][:200]}" for f in FINDINGS[:80])
        pytest.fail(f"{len(FINDINGS)} red-team findings:\n{lines}")
