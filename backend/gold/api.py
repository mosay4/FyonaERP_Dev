"""Localhost HTTP API of the gold service (plain asyncio, no framework).

Envelope: ``{"ok": true, "data": {...}}`` or
``{"ok": false, "error": {"code": "...", "message": "..."}}``.
Shapes of ``data`` are documented in ``app/api/v1/gold.py`` (FYONA router).
"""
from __future__ import annotations

import asyncio
import json
import logging
import time
from datetime import date, datetime, timezone
from urllib.parse import parse_qs, urlsplit

from . import advice as advice_mod
from . import making_charges
from .currencies import FIAT
from .history import adjusted_daily, paxg_basis_by_date
from .karats import KARATS, PURITY, TROY_OUNCE_GRAMS, karat_table, normalize_karat

log = logging.getLogger("gold.api")

RANGES = {"1d": ("5m", 1), "1w": ("1h", 7), "1m": ("1h", 30), "6m": ("1d", 182), "1y": ("1d", 365),
          "5y": ("1d", 5 * 365), "max": ("1d", None)}
MAX_BODY = 64 * 1024


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


class GoldApp:
    """Request handling; holds references to the live state of the service."""

    def __init__(self, store, aggregator, state: dict):
        self.store = store
        self.agg = aggregator
        self.state = state  # fx, analysis, started, trained info ...

    # -- helpers ------------------------------------------------------------
    def fx(self, currency: str | None) -> tuple[str, float, str | None]:
        cur = (currency or "USD").upper()
        if cur == "USD":
            return "USD", 1.0, (self.state.get("fx") or {}).get("date")
        fx = self.state.get("fx") or {}
        rate = (fx.get("rates") or {}).get(cur)
        if not rate or cur not in FIAT:
            raise ApiError(400, "UNKNOWN_CURRENCY", f"unknown currency {cur}")
        return cur, float(rate), fx.get("date")

    def live_basis(self) -> float | None:
        b = self.agg.basis()[0]
        if b:
            return b
        bd = paxg_basis_by_date(self.store)
        bd.pop("__backfill__", None)
        return bd[max(bd)] if bd else None

    # -- endpoints ----------------------------------------------------------
    def price(self, q: dict) -> dict:
        cur, rate, fx_date = self.fx(q.get("currency"))
        s = self.agg.snapshot()
        if s["price"] is None:
            raise ApiError(503, "NO_PRICE", "no validated price yet")
        ind = s.get("indicative")
        return {
            "currency": cur, "fx_rate": rate, "fx_date": fx_date,
            "spot_usd_oz": round(s["price"], 3),
            "bid_usd_oz": s["bid"], "ask_usd_oz": s["ask"],
            "price_oz": round(s["price"] * rate, 3),
            "gram_24k_pure": round(s["price"] / TROY_OUNCE_GRAMS * rate, 4),
            "karats": karat_table(s["price"], rate),
            "purity": PURITY,
            "status": s["status"], "age_s": s["age_s"], "ts": s["ts"], "market": s["market"],
            "sources_used": s["sources_used"], "disputed": s["disputed"], "rejected": s["rejected"],
            "indicative": None if not ind else {
                "price_oz": round(ind["price"] * rate, 3), "karats": karat_table(ind["price"], rate),
                "note": ind["note"], "basis": ind["basis"]},
            "cross_check": s["cross_check"],
        }

    def history(self, q: dict) -> dict:
        rng = q.get("range", "1m")
        if rng not in RANGES:
            raise ApiError(400, "BAD_RANGE", "range must be one of " + ",".join(RANGES))
        cur, rate, _ = self.fx(q.get("currency"))
        interval, days = RANGES[rng]
        now = time.time()
        pts: list[list] = []
        fx_mode = "current_rate"
        source = "paxg_basis_adjusted"
        if interval != "1d":
            b = self.live_basis() or 1.0
            since = int((now - days * 86400) * 1000)
            for ts, o, h, l, c, v in self.store.intraday(interval, since):
                pts.append([ts, round(c * b * rate, 3)])
            snap = self.agg.snapshot()
            if snap["price"] and snap["status"] == "live":
                pts.append([int(snap["ts"] * 1000), round(snap["price"] * rate, 3)])
        else:
            rows = adjusted_daily(self.store)
            # no live basis measured yet for past days -> level-align with today's live basis
            lb = self.live_basis()
            scale = lb if (lb and not self.store.get("basis_daily")) else 1.0
            fxh = {}
            if cur != "USD":
                fxh = dict(self.store.fx_series(cur))
                fx_mode = "daily_historical_rates_from_2024-03-02_else_current"
            cutoff = None if days is None else (datetime.fromtimestamp(now - days * 86400, timezone.utc)
                                                .date().isoformat())
            if rng == "max":
                first = rows[0]["date"] if rows else "9999"
                for d, _, _, _, c, _ in self.store.daily("freegold_wb"):
                    if d < first:
                        pts.append([_ms(d), round(c * fxh.get(d, rate), 3)])
                source = "worldbank_monthly_then_paxg_basis_adjusted"
            for r in rows:
                if cutoff and r["date"] < cutoff:
                    continue
                pts.append([_ms(r["date"]), round(r["close"] * scale * fxh.get(r["date"], rate), 3)])
        return {"range": rng, "currency": cur, "interval": interval if rng != "max" else "1mo/1d",
                "unit": "per_troy_oz", "gram_factor_24k": round(PURITY["24K"] / TROY_OUNCE_GRAMS, 8),
                "source": source, "fx_mode": fx_mode, "count": len(pts), "points": pts}

    def analysis(self) -> dict:
        a = self.state.get("analysis")
        if not a:
            raise ApiError(503, "ANALYSIS_NOT_READY", "engine has not produced an analysis yet")
        return a

    def advice(self, body: dict) -> dict:
        if not isinstance(body, dict):
            raise ApiError(400, "BAD_BODY", "JSON object expected")
        question = body.get("question", "now")
        if question not in advice_mod.QUESTIONS:
            raise ApiError(400, "BAD_QUESTION", "question must be buy, sell or now")
        pos = body.get("position")
        cur, rate, _ = self.fx((pos or {}).get("currency") or body.get("currency"))
        snap = self.agg.snapshot()
        try:
            out = advice_mod.advise(question, self.state.get("analysis") or {}, snap["price"], rate, pos)
        except (ValueError, TypeError) as e:
            raise ApiError(400, "BAD_POSITION", str(e)[:100]) from None
        out["currency"] = cur
        out["price_status"] = snap["status"]
        return out

    def making_charge(self, q: dict) -> dict:
        cur, rate, _ = self.fx(q.get("currency"))
        snap = self.agg.snapshot()
        if snap["price"] is None:
            raise ApiError(503, "NO_PRICE", "no validated price yet")
        try:
            grams = float(q.get("grams", "1"))
            out = making_charges.estimate(q.get("country", "default"), q.get("karat", "21K"), grams,
                                          q.get("type", "jewelry"), snap["price"], rate, cur)
        except ValueError as e:
            raise ApiError(400, "BAD_PARAMS", str(e)[:100]) from None
        out["price_status"] = snap["status"]
        out["countries"] = making_charges.COUNTRIES
        return out

    def events(self, q: dict) -> dict:
        try:
            since = float(q.get("since", "0") or 0)
            limit = max(1, min(200, int(q.get("limit", "50"))))
        except ValueError:
            raise ApiError(400, "BAD_PARAMS", "since must be epoch seconds") from None
        evs = self.store.events(since, limit)
        return {"events": evs, "count": len(evs), "now": time.time()}

    def currencies(self) -> dict:
        fx = self.state.get("fx") or {}
        rates = {k: v for k, v in (fx.get("rates") or {}).items() if k in FIAT}
        return {"base": "USD", "date": fx.get("date"), "count": len(rates), "rates": rates,
                "karats": KARATS}

    def health(self) -> dict:
        snap = self.agg.snapshot()
        bt = self.store.get("backtest") or {}
        hist = self.store.get("history_refresh") or {}
        return {
            "status": "ok" if snap["status"] in ("live", "delayed") or snap["market"] == "closed" else "degraded",
            "uptime_s": round(time.time() - self.state.get("started", time.time())),
            "price": {k: snap[k] for k in ("status", "age_s", "market", "sources_used", "disputed",
                                           "rejected", "basis", "cross_check")},
            "sources": self.agg.health(),
            "fx": {"date": (self.state.get("fx") or {}).get("date"),
                   "count": len((self.state.get("fx") or {}).get("rates") or {})},
            "history": {"last_refresh": hist.get("at"), "paxg_last_day": self.store.last_daily_date("paxg"),
                        "tasks": self.state.get("tasks", {})},
            "engine": {"trained_at": bt.get("trained_at"), "rows": bt.get("rows"),
                       "scored_at": (self.state.get("analysis") or {}).get("generated_at"),
                       "chosen": {h: {"model": v.get("chosen"), "significant": v.get("significant")}
                                  for h, v in (bt.get("horizons") or {}).items()}},
        }

    # -- dispatch -------------------------------------------------------------
    async def handle(self, method: str, target: str, body: bytes = b"") -> tuple[int, dict]:
        u = urlsplit(target)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        path = u.path.rstrip("/")
        try:
            if method == "GET" and path == "/v1/price":
                data = self.price(q)
            elif method == "GET" and path == "/v1/history":
                data = await asyncio.to_thread(self.history, q)
            elif method == "GET" and path == "/v1/analysis":
                data = self.analysis()
            elif method == "POST" and path == "/v1/advice":
                try:
                    payload = json.loads(body or b"{}")
                except ValueError:
                    raise ApiError(400, "BAD_BODY", "invalid JSON") from None
                data = self.advice(payload)
            elif method == "GET" and path == "/v1/making-charge":
                data = self.making_charge(q)
            elif method == "GET" and path == "/v1/events":
                data = self.events(q)
            elif method == "GET" and path == "/v1/currencies":
                data = self.currencies()
            elif method == "GET" and path == "/v1/health":
                data = self.health()
            else:
                raise ApiError(404, "NOT_FOUND", "unknown endpoint")
            return 200, {"ok": True, "data": data}
        except ApiError as e:
            return e.status, {"ok": False, "error": {"code": e.code, "message": e.message}}
        except Exception:  # noqa: BLE001
            log.exception("handler failed for %s %s", method, path)  # path only: never bodies
            return 500, {"ok": False, "error": {"code": "INTERNAL", "message": "internal error"}}


def _ms(d: str) -> int:
    return int(datetime.combine(date.fromisoformat(d), datetime.min.time(), timezone.utc).timestamp() * 1000)


REASONS = {200: "OK", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed",
           413: "Payload Too Large", 500: "Internal Server Error", 503: "Service Unavailable"}


async def serve(app: GoldApp, host: str, port: int) -> asyncio.base_events.Server:
    async def on_conn(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        status, payload = 400, {"ok": False, "error": {"code": "BAD_REQUEST", "message": "bad request"}}
        try:
            line = await asyncio.wait_for(reader.readline(), 10)
            parts = line.decode("latin-1").split()
            headers = {}
            while True:
                h = await asyncio.wait_for(reader.readline(), 10)
                if h in (b"\r\n", b"\n", b""):
                    break
                k, _, v = h.decode("latin-1").partition(":")
                headers[k.strip().lower()] = v.strip()
            if len(parts) >= 2:
                n = int(headers.get("content-length") or 0)
                if n > MAX_BODY:
                    status, payload = 413, {"ok": False, "error": {"code": "TOO_LARGE", "message": "body too large"}}
                else:
                    body = await asyncio.wait_for(reader.readexactly(n), 10) if n else b""
                    status, payload = await app.handle(parts[0].upper(), parts[1], body)
        except (asyncio.TimeoutError, asyncio.IncompleteReadError, ValueError, ConnectionError):
            pass
        try:
            raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False,
                             default=_json_default).encode()
        except ValueError:
            raw = json.dumps(_clean(payload), ensure_ascii=False, separators=(",", ":"),
                             default=_json_default).encode()
        head = (f"HTTP/1.1 {status} {REASONS.get(status, 'OK')}\r\nContent-Type: application/json; charset=utf-8\r\n"
                f"Content-Length: {len(raw)}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
        try:
            writer.write(head.encode() + raw)
            await writer.drain()
        except ConnectionError:
            pass
        finally:
            writer.close()

    return await asyncio.start_server(on_conn, host, port, limit=MAX_BODY + 4096)


def _json_default(o):
    try:
        import numpy as np
        if isinstance(o, np.generic):
            return o.item()
    except ImportError:
        pass
    return str(o)


def _clean(o):
    import math
    if isinstance(o, float):
        return o if math.isfinite(o) else None
    if isinstance(o, dict):
        return {k: _clean(v) for k, v in o.items()}
    if isinstance(o, (list, tuple)):
        return [_clean(v) for v in o]
    return o
