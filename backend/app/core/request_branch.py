"""The signed branch token of the request being served (X-Branch-Token),
for services that decide per branch without a request object (chat staff,
owner 08-12e: an employee's chat permission is per branch)."""
from contextvars import ContextVar
from typing import Optional

_token: ContextVar[Optional[str]] = ContextVar("fyona_branch_token", default=None)


def current_token() -> Optional[str]:
    return _token.get()


async def guard(request, call_next):
    reset = _token.set(request.headers.get("x-branch-token"))
    try:
        return await call_next(request)
    finally:
        _token.reset(reset)
