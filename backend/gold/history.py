"""History / macro / news ingestion (incremental, keyless sources).

* Binance PAXG/USDT klines (``data-api.binance.vision``), 1d since 2020-08,
  1h for ~400 days, 5m for 3 days. Stored RAW; basis-adjusted on read.
* currency-api (fawazahmed0, CC0) daily snapshots since 2024-03-02: every
  world currency per USD (history conversion), plus ``xau`` kept as a loose
  daily cross-check (it tracks PAXG, ~1 % below spot, so it is not used for
  the basis; the basis is measured live, see ``paxg_basis_by_date``).
* freegoldapi.com: only the World Bank monthly series is kept by default
  (World Bank Pink Sheet, CC BY 4.0). Its Yahoo-Finance and MeasuringWorth
  records are marked "non-profit educational purposes" and are skipped
  unless ``allow_noncommercial`` is set.
* FRED graph CSV (no key): DFII10, DTWEXBGS, T10YIE, FEDFUNDS, CPIAUCSL.
* GDELT DOC 2.0 timelines (volume + tone), >= 6 s between requests, hourly.
"""
from __future__ import annotations

import asyncio
import csv
import io
import logging
import math
import statistics
import time
from datetime import date, datetime, timedelta, timezone
from urllib.parse import quote

import httpx

from .store import Store

log = logging.getLogger("gold.history")

BINANCE_KLINES = "https://data-api.binance.vision/api/v3/klines"
FX_CDN = "https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@{tag}/v1/currencies/usd.min.json"
FX_FALLBACK = "https://{tag}.currency-api.pages.dev/v1/currencies/usd.min.json"
FX_FIRST_DATE = "2024-03-02"
FREEGOLD = "https://freegoldapi.com/data/latest.json"
FRED = "https://fred.stlouisfed.org/graph/fredgraph.csv?id={sid}"
FRED_SERIES = ["DFII10", "DTWEXBGS", "T10YIE", "FEDFUNDS", "CPIAUCSL"]
GDELT = "https://api.gdeltproject.org/api/v2/doc/doc"
GDELT_QUERIES = {
    "gold_price": '"gold price"',
    "gold_macro": 'gold (inflation OR "federal reserve" OR "central bank" OR "interest rates")',
}
PAXG_START_MS = int(datetime(2020, 8, 1, tzinfo=timezone.utc).timestamp() * 1000)
UA: dict[str, str] = {}  # default httpx UA (FRED drops unknown custom UAs)


def iso(d: date) -> str:
    return d.isoformat()


async def fetch_klines(client: httpx.AsyncClient, interval: str, start_ms: int,
                       end_ms: int | None = None, symbol: str = "PAXGUSDT") -> list[tuple]:
    """All klines from ``start_ms`` (paginated, 1000 per request).
    Returns (open_ms, o, h, l, c, quote_volume_usd); the still-open candle is dropped."""
    out: list[tuple] = []
    now_ms = int(time.time() * 1000)
    cur = start_ms
    for _ in range(200):
        params = {"symbol": symbol, "interval": interval, "startTime": cur, "limit": 1000}
        if end_ms:
            params["endTime"] = end_ms
        r = await client.get(BINANCE_KLINES, params=params, headers=UA, timeout=30)
        r.raise_for_status()
        rows = r.json()
        if not rows:
            break
        for k in rows:
            if int(k[6]) >= now_ms:  # close time in the future: candle still open
                continue
            out.append((int(k[0]), float(k[1]), float(k[2]), float(k[3]), float(k[4]), float(k[7])))
        if len(rows) < 1000:
            break
        cur = int(rows[-1][0]) + 1
        await asyncio.sleep(0.25)
    return out


async def refresh_paxg(store: Store, client: httpx.AsyncClient) -> dict:
    res = {}
    last = store.last_daily_date("paxg")
    start = PAXG_START_MS if not last else int(datetime.fromisoformat(last).replace(
        tzinfo=timezone.utc).timestamp() * 1000)
    rows = await fetch_klines(client, "1d", start)
    store.upsert_daily("paxg", [
        (datetime.fromtimestamp(t / 1000, timezone.utc).date().isoformat(), o, h, l, c, v)
        for t, o, h, l, c, v in rows])
    res["1d"] = len(rows)
    now_ms = int(time.time() * 1000)
    for interval, days in (("1h", 400), ("5m", 3)):
        last_ts = store.last_intraday_ts(interval)
        start = max(now_ms - days * 86400_000, (last_ts or 0) + 1)
        rows = await fetch_klines(client, interval, start)
        store.upsert_intraday(interval, rows)
        store.prune_intraday(interval, now_ms - days * 86400_000)
        res[interval] = len(rows)
    return res


def _fx_rates(payload: dict) -> dict[str, float]:
    usd = payload.get("usd") or {}
    out = {}
    for k, v in usd.items():
        if len(k) == 3 and k.isalpha() and isinstance(v, (int, float)) and v > 0 and math.isfinite(v):
            out[k.upper()] = float(v)
    return out


async def fetch_fx(client: httpx.AsyncClient, tag: str = "latest") -> dict | None:
    for url in (FX_CDN.format(tag=tag), FX_FALLBACK.format(tag=tag)):
        try:
            r = await client.get(url, headers=UA, timeout=30)
            if r.status_code == 200:
                return r.json()
        except (httpx.HTTPError, ValueError) as e:
            log.info("fx fetch %s failed: %s", url, e)
    return None


def store_fx_payload(store: Store, payload: dict) -> dict[str, float]:
    rates = _fx_rates(payload)
    d = payload.get("date")
    if d and rates:
        store.upsert_fx(d, rates)
        if rates.get("XAU"):
            px = 1.0 / rates["XAU"]
            store.upsert_daily("fxapi_xau", [(d, None, None, None, px, None)])
    return rates


async def refresh_fx_history(store: Store, client: httpx.AsyncClient, concurrency: int = 3,
                             max_days: int | None = None) -> int:
    have = store.fx_dates()
    d0 = date.fromisoformat(FX_FIRST_DATE)
    today = datetime.now(timezone.utc).date()
    missing = [iso(d0 + timedelta(i)) for i in range((today - d0).days)
               if iso(d0 + timedelta(i)) not in have]
    if max_days:
        missing = missing[-max_days:]
    sem = asyncio.Semaphore(concurrency)
    done = 0

    async def one(tag: str):
        nonlocal done
        async with sem:
            p = await fetch_fx(client, tag)
            if p and p.get("date"):
                store_fx_payload(store, p)
                done += 1
            await asyncio.sleep(0.2)

    for i in range(0, len(missing), 60):
        await asyncio.gather(*(one(t) for t in missing[i:i + 60]))
    return done


async def refresh_freegold(store: Store, client: httpx.AsyncClient, allow_noncommercial: bool = False) -> int:
    r = await client.get(FREEGOLD, headers=UA, timeout=60)
    r.raise_for_status()
    wb, other = [], []
    for rec in r.json():
        try:
            d, p, src = rec["date"], float(rec["price"]), str(rec.get("source", ""))
        except (KeyError, TypeError, ValueError):
            continue
        if "GBP)" in src and "->USD" not in src:
            continue  # GBP-denominated
        if src == "worldbank":
            wb.append((d, None, None, None, p, None))
        elif allow_noncommercial:
            other.append((d, None, None, None, p, None))
    store.upsert_daily("freegold_wb", wb)
    if other:
        store.upsert_daily("freegold_other", other)
    store.put("freegold_meta", {"fetched": time.time(), "worldbank_rows": len(wb),
                                "other_rows": len(other), "allow_noncommercial": allow_noncommercial})
    return len(wb) + len(other)


def parse_fred_csv(text: str) -> list[tuple[str, float]]:
    rows = []
    rd = csv.reader(io.StringIO(text))
    next(rd, None)
    for rec in rd:
        if len(rec) < 2:
            continue
        try:
            rows.append((rec[0], float(rec[1])))
        except ValueError:
            continue  # "." = missing
    return rows


async def refresh_fred(store: Store, client: httpx.AsyncClient) -> dict:
    out = {}
    for sid in FRED_SERIES:
        try:
            r = await client.get(FRED.format(sid=sid), headers=UA, timeout=60)
            r.raise_for_status()
            rows = parse_fred_csv(r.text)
            before = store.macro(sid)
            store.upsert_macro(sid, rows)
            out[sid] = {"rows": len(rows), "last": rows[-1][0] if rows else None,
                        "new_obs": bool(rows and (not before or rows[-1][0] > before[-1][0]))}
        except (httpx.HTTPError, ValueError) as e:
            out[sid] = {"error": str(e)[:120]}
        await asyncio.sleep(1)
    return out


async def refresh_gdelt(store: Store, client: httpx.AsyncClient) -> dict:
    out = {}
    for key, q in GDELT_QUERIES.items():
        for mode, kind in (("timelinevolraw", "volume"), ("timelinetone", "tone")):
            url = f"{GDELT}?query={quote(q)}&mode={mode}&format=json&timespan=90d&timelinesmooth=0"
            try:
                r = await client.get(url, headers=UA, timeout=60)
                if "limit requests" in r.text[:200]:
                    out[f"{key}:{kind}"] = "rate_limited"
                    await asyncio.sleep(6.5)
                    continue
                data = r.json()
                series = data["timeline"][0]["data"]
                rows = []
                for p in series:
                    v = p.get("value")
                    if kind == "volume" and isinstance(p.get("norm"), (int, float)) and p["norm"]:
                        v = 1e6 * p["value"] / p["norm"]  # articles per million monitored
                    rows.append((p["date"], float(v)))
                store.upsert_gdelt(key, kind, rows)
                out[f"{key}:{kind}"] = len(rows)
            except (httpx.HTTPError, ValueError, KeyError, IndexError, TypeError) as e:
                out[f"{key}:{kind}"] = f"error: {str(e)[:80]}"
            await asyncio.sleep(6.5)  # GDELT: max one request per 5 s
    return out


# -- series assembly -----------------------------------------------------

def paxg_basis_by_date(store: Store) -> dict[str, float]:
    """spot/PAXG basis per date, measured LIVE by the aggregator (median of
    the day's samples, kv ``basis_daily``). Dates before the first live
    measurement use the earliest measured value (``__backfill__``); without
    any measurement the basis is 1.0. Note: currency-api's XAU tracks PAXG
    closely (it is ~1 % off Swissquote / gold-api spot), so it is NOT used
    for the basis - only as a loose daily cross-check."""
    daily = store.get("basis_daily", {}) or {}
    out = {d: float(r) for d, r in daily.items() if 0.9 < float(r) < 1.1}
    out["__backfill__"] = out[min(out)] if out else 1.0
    return out


def record_basis(store: Store, day: str, ratio: float, keep_days: int = 4000) -> None:
    daily = store.get("basis_daily", {}) or {}
    daily[day] = round(float(ratio), 6)
    if len(daily) > keep_days:
        for k in sorted(daily)[:-keep_days]:
            daily.pop(k)
    store.put("basis_daily", daily)


def adjusted_daily(store: Store, weekdays_only: bool = True) -> list[dict]:
    """PAXG daily candles adjusted to spot-equivalent USD/oz."""
    basis = paxg_basis_by_date(store)
    back = basis.pop("__backfill__", 1.0)
    rows = []
    cur = back
    for d, o, h, l, c, v in store.daily("paxg"):
        cur = basis.get(d, cur)  # carried forward between measurements
        if weekdays_only and date.fromisoformat(d).weekday() >= 5:
            continue
        rows.append({"date": d, "open": o * cur, "high": h * cur, "low": l * cur, "close": c * cur,
                     "volume_usd": v, "basis": cur})
    return rows


def latest_basis(store: Store) -> float | None:
    b = paxg_basis_by_date(store)
    b.pop("__backfill__", None)
    return b[max(b)] if b else None


async def refresh_all(store: Store, allow_noncommercial: bool = False, gdelt: bool = True) -> dict:
    """One full incremental refresh (used by the service and the CLI)."""
    res: dict = {}
    async with httpx.AsyncClient(follow_redirects=True) as client:
        for name, coro in (("paxg", refresh_paxg(store, client)),
                           ("fx_history_days", refresh_fx_history(store, client)),
                           ("freegold", refresh_freegold(store, client, allow_noncommercial)),
                           ("fred", refresh_fred(store, client))):
            try:
                res[name] = await coro
            except Exception as e:  # noqa: BLE001 - one source failing must not stop others
                res[name] = f"error: {e!s:.120}"
        if gdelt:
            res["gdelt"] = await refresh_gdelt(store, client)
    store.put("history_refresh", {"at": time.time(), "result": res})
    return res


if __name__ == "__main__":
    import argparse
    import json
    ap = argparse.ArgumentParser(description="Refresh gold history into the state dir")
    ap.add_argument("--state", required=True)
    ap.add_argument("--no-gdelt", action="store_true")
    a = ap.parse_args()
    logging.basicConfig(level=logging.INFO)
    print(json.dumps(asyncio.run(refresh_all(Store.in_state(a.state), gdelt=not a.no_gdelt)), indent=1))
