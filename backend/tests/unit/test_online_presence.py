"""Connected-now counter: marks only accepted signed-in requests, writes them
in one statement, and never disturbs the API."""
import base64
import json

import pytest

from app.core import online_presence as op


def _token(sub):
    body = base64.urlsafe_b64encode(json.dumps({"sub": sub}).encode()).decode().rstrip("=")
    return f"Bearer aaa.{body}.sig"


def test_subject_is_read_from_a_bearer_token_only():
    assert op.subject_of(_token("user-1")) == "user-1"
    assert op.subject_of(_token("x" * 300)) == "x" * 80
    for bad in (None, "", "Basic abc", "Bearer not-a-jwt", "Bearer a.b.c", "Bearer a.%%%.c", _token("")):
        assert op.subject_of(bad) is None


async def _call(status, auth):
    async def app(scope, receive, send):
        await send({"type": "http.response.start", "status": status, "headers": []})
        await send({"type": "http.response.body", "body": b""})

    sent = []

    async def send(m):
        sent.append(m)

    headers = [(b"authorization", auth.encode())] if auth else []
    await op.Layer(app)({"type": "http", "headers": headers}, None, send)
    return sent


@pytest.mark.asyncio
async def test_only_accepted_signed_in_requests_count():
    op._seen.clear()
    assert len(await _call(200, _token("u1"))) == 2            # the response passes through untouched
    await _call(404, _token("u2"))                             # signed in, wrong path: still a connected user
    await _call(401, _token("forged"))
    await _call(403, _token("blocked"))
    await _call(200, None)
    await _call(200, "Bearer junk")
    assert set(op._seen) == {"u1", "u2"}


class _Session:
    def __init__(self, log, fail=False):
        self.log, self.fail = log, fail

    async def __aenter__(self):
        return self

    async def __aexit__(self, *a):
        return False

    async def execute(self, stmt, params=None):
        if self.fail:
            raise RuntimeError("database away")
        self.log.append((str(stmt), params))

    async def commit(self):
        self.log.append(("commit", None))


@pytest.mark.asyncio
async def test_flush_writes_one_sorted_batch_and_keeps_marks_when_the_database_is_away():
    op._seen.clear()
    op._ready = False
    op._last_prune = 0.0
    op.mark("b", 1000.0)
    op.mark("a", 2000.0)
    log = []
    assert await op.flush(lambda: _Session(log)) == 2
    inserts = [(s, p) for s, p in log if s.startswith("INSERT")]
    assert len(inserts) == 1 and inserts[0][1]["ids"] == ["a", "b"] and len(inserts[0][1]["stamps"]) == 2
    assert any("CREATE TABLE IF NOT EXISTS online_presence" in s for s, _ in log) and any(s.startswith("DELETE") for s, _ in log)
    assert op._seen == {} and await op.flush(lambda: _Session(log)) == 0

    op.mark("c", 3000.0)
    assert await op.flush(lambda: _Session([], fail=True)) == 0       # no exception reaches the caller
    assert op._seen == {"c": 3000.0}                                  # written on the next round
    op._seen.clear()
