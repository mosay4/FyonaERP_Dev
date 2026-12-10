"""Minimal keep-alive HTTP/1.1 client for the load generator (test tool only).

Same surface as the part of httpx.AsyncClient the scenario uses
(post/get -> .status_code/.text/.json()) and the same error classes
(httpx.ReadTimeout, httpx.RemoteProtocolError, ...), so the scenario logic
and its error accounting are unchanged. It exists because httpx cost the
generator ~9 ms CPU per request: at 2,000 devices the generator, not the
server, was the limit.
"""
from __future__ import annotations

import asyncio
import json as _json
from collections import deque
from urllib.parse import urlsplit

import httptools
import httpx


class Response:
    __slots__ = ("status_code", "headers", "content")

    def __init__(self, status, headers, content):
        self.status_code, self.headers, self.content = status, headers, content

    @property
    def text(self):
        return self.content.decode("utf-8", "replace")

    def json(self):
        return _json.loads(self.content)


class _Conn:
    def __init__(self, reader, writer):
        self.r, self.w = reader, writer
        self.status = 0
        self.headers = {}
        self.body = []
        self.done = False
        self.p = httptools.HttpResponseParser(self)

    # httptools callbacks
    def on_header(self, name, value):
        self.headers[name.decode().lower()] = value.decode()

    def on_body(self, body):
        self.body.append(body)

    def on_message_complete(self):
        self.done = True

    async def roundtrip(self, data: bytes) -> Response:
        self.headers, self.body, self.done = {}, [], False
        self.p = httptools.HttpResponseParser(self)
        self.w.write(data)
        await self.w.drain()
        while not self.done:
            chunk = await self.r.read(65536)
            if not chunk:
                raise httpx.RemoteProtocolError("Server disconnected without sending a response.")
            try:
                self.p.feed_data(chunk)
            except httptools.HttpParserUpgrade:
                pass
        return Response(self.p.get_status_code(), self.headers, b"".join(self.body))

    def close(self):
        try:
            self.w.close()
        except Exception:
            pass


class AsyncClient:
    def __init__(self, base_url: str, timeout: float = 60, limits=None, headers=None):
        u = urlsplit(base_url)
        self.host, self.port = u.hostname, u.port or 80
        self.prefix = u.path.rstrip("/")
        self.timeout = timeout
        self.default_headers = dict(headers or {})
        self.idle: deque[_Conn] = deque()

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        while self.idle:
            self.idle.pop().close()

    async def _conn(self) -> _Conn:
        now = asyncio.get_running_loop().time()
        while self.idle:
            conn = self.idle.pop()
            # Like httpx: never reuse a connection the server has closed
            # (uvicorn drops idle keep-alive connections after 10 s).
            if conn.r.at_eof() or conn.w.is_closing() or now - conn.idle_since > 8:
                conn.close()
                continue
            return conn
        try:
            r, w = await asyncio.wait_for(asyncio.open_connection(self.host, self.port), self.timeout)
        except asyncio.TimeoutError:
            raise httpx.ConnectTimeout("connect timeout") from None
        except OSError as e:
            raise httpx.ConnectError(str(e)) from None
        return _Conn(r, w)

    async def request(self, method, path, json=None, headers=None):
        body = b"" if json is None else _json.dumps(json, separators=(",", ":")).encode()
        h = {**self.default_headers, **(headers or {})}
        lines = [f"{method} {self.prefix}{path} HTTP/1.1", f"Host: {self.host}:{self.port}",
                 f"Content-Length: {len(body)}"]
        if json is not None:
            lines.append("Content-Type: application/json")
        lines += [f"{k}: {v}" for k, v in h.items()]
        data = ("\r\n".join(lines) + "\r\n\r\n").encode() + body
        conn = await self._conn()
        try:
            resp = await asyncio.wait_for(conn.roundtrip(data), self.timeout)
        except asyncio.TimeoutError:
            conn.close()
            raise httpx.ReadTimeout("read timeout") from None
        except (ConnectionError, OSError) as e:
            conn.close()
            raise httpx.ReadError(str(e)) from None
        except httpx.HTTPError:
            conn.close()
            raise
        except BaseException:
            conn.close()
            raise
        if resp.headers.get("connection", "").lower() == "close":
            conn.close()
        else:
            conn.idle_since = asyncio.get_running_loop().time()
            self.idle.append(conn)
        return resp

    async def post(self, path, json=None, headers=None):
        return await self.request("POST", path, json=json, headers=headers)

    async def get(self, path, headers=None):
        return await self.request("GET", path, headers=headers)
