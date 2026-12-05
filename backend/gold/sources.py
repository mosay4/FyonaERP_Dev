"""Live source clients feeding the Aggregator.

* Swissquote public BBO feed (poll 5 s): median mid across platforms of the
  ``prime`` spread profile; quote timestamp from the feed.
* gold-api.com (poll 10 s): ``price`` + ``updatedAt`` (re-stamped while the
  market is closed - the aggregator ages repeated values).
* Binance ``paxgusdt@bookTicker`` and Kraken v2 ``ticker`` PAXG/USD
  WebSockets: proxies, reconnect with exponential backoff (1 s .. 60 s + jitter).
"""
from __future__ import annotations

import asyncio
import json
import logging
import random
import statistics
import time
from datetime import datetime

import httpx

from .aggregator import Aggregator

log = logging.getLogger("gold.sources")

SWISSQUOTE = "https://forex-data-feed.swissquote.com/public-quotes/bboquotes/instrument/XAU/USD"
GOLDAPI = "https://api.gold-api.com/price/XAU"
BINANCE_WS = "wss://data-stream.binance.vision/ws/paxgusdt@bookTicker"
KRAKEN_WS = "wss://ws.kraken.com/v2"


def parse_swissquote(payload) -> tuple[float, float, float, float]:
    mids, bids, asks, tss = [], [], [], []
    for plat in payload or []:
        profs = {p.get("spreadProfile"): p for p in plat.get("spreadProfilePrices", [])}
        p = profs.get("prime") or next(iter(profs.values()), None)
        if not p:
            continue
        b, a = float(p["bid"]), float(p["ask"])
        bids.append(b)
        asks.append(a)
        mids.append((b + a) / 2)
        tss.append(float(plat.get("ts", 0)) / 1000)
    if not mids:
        raise ValueError("no quotes")
    return statistics.median(mids), statistics.median(bids), statistics.median(asks), max(tss)


def parse_goldapi(payload) -> tuple[float, float | None]:
    px = float(payload["price"])
    ts = payload.get("updatedAt")
    t = datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp() if ts else None
    return px, t


async def poll(agg: Aggregator, name: str, url: str, parse, every: float, client: httpx.AsyncClient):
    while True:
        try:
            r = await client.get(url, timeout=10)
            r.raise_for_status()
            res = parse(r.json())
            if name == "swissquote":
                mid, b, a, ts = res
                agg.update(name, mid, ts, b, a)
            else:
                px, ts = res
                agg.update(name, px, ts)
        except Exception as e:  # noqa: BLE001 - keep polling; failover is the aggregator's job
            agg.error(name, f"{type(e).__name__}: {e}")
            await asyncio.sleep(min(60, every * 3))
        await asyncio.sleep(every)


async def _ws_loop(agg: Aggregator, name: str, url: str, on_open, on_msg):
    import websockets
    delay = 1.0
    while True:
        try:
            async with websockets.connect(url, ping_interval=20, ping_timeout=20, open_timeout=15,
                                          max_size=2 ** 20) as ws:
                agg.set_connected(name, True)
                await on_open(ws)
                delay = 1.0
                while True:
                    msg = await asyncio.wait_for(ws.recv(), timeout=90)
                    on_msg(json.loads(msg))
        except asyncio.CancelledError:
            raise
        except Exception as e:  # noqa: BLE001
            agg.set_connected(name, False)
            agg.error(name, f"{type(e).__name__}: {e}")
        await asyncio.sleep(delay + random.random())
        delay = min(60.0, delay * 2)


async def binance_ws(agg: Aggregator, name: str = "binance_paxg"):
    async def on_open(ws):
        return None

    def on_msg(m):
        if "b" in m and "a" in m:
            agg.update(name, None, None, float(m["b"]), float(m["a"]))

    await _ws_loop(agg, name, BINANCE_WS, on_open, on_msg)


async def kraken_ws(agg: Aggregator, name: str = "kraken_paxg"):
    async def on_open(ws):
        await ws.send(json.dumps({"method": "subscribe",
                                  "params": {"channel": "ticker", "symbol": ["PAXG/USD"]}}))

    def on_msg(m):
        if m.get("channel") == "ticker" and m.get("data"):
            d = m["data"][0]
            b, a = d.get("bid"), d.get("ask")
            if b and a:
                agg.update(name, None, None, float(b), float(a))
            elif d.get("last"):
                agg.update(name, float(d["last"]), None)

    await _ws_loop(agg, name, KRAKEN_WS, on_open, on_msg)


def now() -> float:
    return time.time()
