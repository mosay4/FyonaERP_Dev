"""Plain ASGI forms of the HTTP layers (stress test 03-12).

Starlette's BaseHTTPMiddleware (``@app.middleware("http")``) runs every
request through an extra task and memory streams; with eight of them it was
half of the server's CPU per request. These classes do exactly what the
former layers did — same checks, same refusals, same headers — without that
machinery.
"""
from __future__ import annotations

from typing import Awaitable, Callable
from uuid import uuid4

from starlette.datastructures import URL, MutableHeaders
from starlette.requests import Request
from starlette.responses import JSONResponse

from app.core.logging import set_correlation_id, set_request_id


class _PassOn:
    """What ``call_next`` hands back to a guard: the guard lets the request go
    on by returning it unchanged."""


_PASS = _PassOn()


async def _call_next(_request):
    return _PASS


def _replay(body: bytes, receive):
    """The guard already read the body (``await request.json()``): give the
    same bytes to the endpoint, then the connection's own messages."""
    sent = False

    async def replay():
        nonlocal sent
        if not sent:
            sent = True
            return {"type": "http.request", "body": body, "more_body": False}
        return await receive()
    return replay


def guard(dispatch: Callable[..., Awaitable]):
    """ASGI middleware class for an ``async def f(request, call_next)`` that
    decides before the request goes on: it returns a response of its own
    (a refusal) or ``await call_next(request)`` untouched."""

    class Guard:
        def __init__(self, app):
            self.app = app

        async def __call__(self, scope, receive, send):
            if scope["type"] != "http":
                await self.app(scope, receive, send)
                return
            request = Request(scope, receive)
            result = await dispatch(request, _call_next)
            if result is not _PASS:
                await result(scope, receive, send)
                return
            body = getattr(request, "_body", None)
            await self.app(scope, _replay(body, receive) if body is not None else receive, send)

    Guard.__name__ = Guard.__qualname__ = f"Guard[{dispatch.__name__}]"
    return Guard


DOCS_CSP = (
    "default-src 'none'; "
    "script-src 'self' https://cdn.jsdelivr.net 'unsafe-inline'; "
    "style-src 'self' https://cdn.jsdelivr.net https://fonts.googleapis.com 'unsafe-inline'; "
    "img-src 'self' https://fastapi.tiangolo.com data:; "
    "font-src 'self' https://fonts.gstatic.com; "
    "connect-src 'self'; "
)

API_CSP = (
    "default-src 'none'; "
    "script-src 'self'; "
    "connect-src 'self'; "
    "img-src 'self'; "
    "style-src 'self'; "
)


class SecurityHeaders:
    """Same headers as the former SecurityHeadersMiddleware."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        path = URL(scope=scope).path

        async def send_with_headers(message):
            if message["type"] == "http.response.start":
                h = MutableHeaders(scope=message)
                h["X-Content-Type-Options"] = "nosniff"
                h["X-Frame-Options"] = "DENY"
                h["Referrer-Policy"] = "strict-origin-when-cross-origin"
                h["Permissions-Policy"] = "camera=(), microphone=(), geolocation=()"
                if path == "/fyona-admin" or path.startswith("/fyona-admin/"):
                    # The admin panel page sends its own policy; voice replies in
                    # the support chat need the microphone on the panel's origin.
                    h["Permissions-Policy"] = "camera=(), microphone=(self), geolocation=()"
                    if "content-security-policy" not in h:
                        h["Content-Security-Policy"] = API_CSP
                elif "/legal/" in path and "content-security-policy" in h:
                    pass  # legal pages send their own hash-pinned policy
                elif path.endswith("/desktop/stripe/card-frame") and "content-security-policy" in h:
                    pass  # the computer's card fields: own policy (Stripe only)
                elif path.startswith("/docs") or path.startswith("/redoc") or path.startswith("/openapi.json"):
                    h["Content-Security-Policy"] = DOCS_CSP
                else:
                    h["Content-Security-Policy"] = API_CSP
            await send(message)

        await self.app(scope, receive, send_with_headers)


_CORS = ("access-control-allow-origin", "access-control-allow-methods",
         "access-control-allow-headers", "access-control-allow-credentials")


class StripMetricsCors:
    """Strip CORS headers from /metrics responses (Prometheus doesn't need them)."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or URL(scope=scope).path != "/metrics":
            await self.app(scope, receive, send)
            return

        async def send_stripped(message):
            if message["type"] == "http.response.start":
                h = MutableHeaders(scope=message)
                for name in _CORS:
                    if name in h:
                        del h[name]
            await send(message)

        await self.app(scope, receive, send_stripped)


class RequestId:
    """Refuse new work while shutting down; tag every request and response
    with X-Correlation-ID / X-Request-ID (also set for the logs)."""

    def __init__(self, app, shutting_down: Callable[[], bool]):
        self.app = app
        self.shutting_down = shutting_down

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        if self.shutting_down():
            # Same refusal, and the connection is closed with it: a device
            # that retries at once on the same keep-alive connection kept
            # the stopping server busy until it was killed (03-12).
            await JSONResponse(content={"success": False, "message": "Server is shutting down"},
                               status_code=503, headers={"Connection": "close"})(scope, receive, send)
            return

        correlation_id = Request(scope).headers.get("X-Correlation-ID", str(uuid4()))
        request_id = str(uuid4())
        set_correlation_id(correlation_id)
        set_request_id(request_id)

        async def send_tagged(message):
            if message["type"] == "http.response.start":
                h = MutableHeaders(scope=message)
                h["X-Correlation-ID"] = correlation_id
                h["X-Request-ID"] = request_id
            await send(message)

        await self.app(scope, receive, send_tagged)
