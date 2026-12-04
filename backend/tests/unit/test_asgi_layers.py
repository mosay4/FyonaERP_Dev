"""The plain ASGI layers answer exactly like the former BaseHTTPMiddleware ones."""

import pytest
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from httpx import ASGITransport, AsyncClient
from starlette.middleware.base import BaseHTTPMiddleware

from app.core import asgi_layers
from app.core.security_middleware import SecurityHeadersMiddleware

STOP = {"now": False}


async def deny_writes_to_ledger(request, call_next):
    if request.method == "POST" and request.url.path == "/ledger":
        body = await request.json()  # a guard may read the body first
        if body.get("blocked"):
            return JSONResponse({"detail": "refused"}, status_code=403)
    return await call_next(request)


async def old_strip_metrics_cors(request, call_next):
    response = await call_next(request)
    if request.url.path == "/metrics":
        for header in ("access-control-allow-origin", "access-control-allow-methods",
                       "access-control-allow-headers", "access-control-allow-credentials"):
            response.headers.pop(header, None)
    return response


async def old_request_id(request, call_next):
    if STOP["now"]:
        return JSONResponse(content={"success": False, "message": "Server is shutting down"}, status_code=503)
    cid = request.headers.get("X-Correlation-ID", "generated")
    response = await call_next(request)
    response.headers["X-Correlation-ID"] = cid
    response.headers["X-Request-ID"] = "rid"
    return response


def build(new: bool) -> FastAPI:
    app = FastAPI()

    @app.post("/ledger")
    async def ledger(request: Request):
        return {"got": await request.json()}

    @app.get("/{path:path}")
    async def anything(path: str):
        return JSONResponse({"path": path}, headers={"access-control-allow-origin": "*"})

    if new:
        app.add_middleware(asgi_layers.SecurityHeaders)
        app.add_middleware(asgi_layers.guard(deny_writes_to_ledger))
        app.add_middleware(asgi_layers.StripMetricsCors)
        app.add_middleware(asgi_layers.RequestId, shutting_down=lambda: STOP["now"])
    else:
        app.add_middleware(SecurityHeadersMiddleware)
        app.add_middleware(BaseHTTPMiddleware, dispatch=deny_writes_to_ledger)
        app.add_middleware(BaseHTTPMiddleware, dispatch=old_strip_metrics_cors)
        app.add_middleware(BaseHTTPMiddleware, dispatch=old_request_id)
    return app


async def answers(app):
    out, metrics = [], None
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://t") as c:
        for method, path, body in (("GET", "/api/v1/x", None), ("GET", "/docs", None),
                                   ("GET", "/fyona-admin/home", None),
                                   ("POST", "/ledger", {"blocked": True}), ("POST", "/ledger", {"a": 1})):
            r = await c.request(method, path, json=body, headers={"X-Correlation-ID": "c-1"})
            h = {k: v for k, v in r.headers.items() if k != "x-request-id"}
            out.append((r.status_code, sorted(h.items()), r.text, "x-request-id" in r.headers))
        try:
            metrics = (await c.get("/metrics")).headers
        except AttributeError:  # the old layer called headers.pop (not in Starlette 1.x)
            metrics = "crashed"
        STOP["now"] = True
        r = await c.get("/api/v1/x")
        STOP["now"] = False
        out.append((r.status_code, r.text))
    return out, metrics


@pytest.mark.asyncio
async def test_new_layers_answer_like_the_old_ones():
    (old, old_metrics), (new, new_metrics) = await answers(build(False)), await answers(build(True))
    assert new == old
    assert new[3][0] == 403 and new[4][2] == '{"got":{"a":1}}'  # the body still reaches the endpoint
    # /metrics: the CORS header is stripped (the old layer crashed there).
    assert old_metrics == "crashed" and "access-control-allow-origin" not in new_metrics


@pytest.mark.asyncio
async def test_shutting_down_refusal_also_closes_the_connection():
    app = build(True)
    STOP["now"] = True
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://t") as c:
            r = await c.get("/api/v1/x")
    finally:
        STOP["now"] = False
    assert r.status_code == 503 and r.json() == {"success": False, "message": "Server is shutting down"}
    assert r.headers["connection"] == "close"


def test_sigterm_still_reaches_the_server(monkeypatch):
    """The app marks itself as stopping AND the server (uvicorn) hears the
    signal: before, the worker refused requests but never stopped."""
    import signal
    from app import main
    heard = []
    monkeypatch.setattr(main, "_previous_sigterm", lambda signum, frame: heard.append(signum))
    monkeypatch.setattr(main, "_shutting_down", False)
    main._handle_sigterm(signal.SIGTERM, None)
    assert main._shutting_down is True and heard == [signal.SIGTERM]
