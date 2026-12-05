"""Live XAU/USD consensus from several keyless sources.

Pure logic (no I/O, injectable clock) so it can be unit-tested.

Source kinds
------------
* ``spot``  - venues quoting XAU/USD spot (Swissquote, gold-api.com). Only
  these form the consensus price.
* ``proxy`` - PAXG (tokenised gold) on Binance / Kraken. PAXG trades at a
  varying basis to spot (often ~0.5-1.5 %), so a proxy is never used raw: a
  rolling median ratio ``spot / proxy`` is learned while spot is live, and the
  basis-adjusted proxy is only used as a cross-check and as a clearly
  labelled ``indicative`` price when spot markets are closed.

Validation
----------
1. sanity: finite, 100 < price < 100000, timestamp not in the future.
2. effective age: a source that keeps repeating the same value (e.g. a feed
   that re-stamps Friday's close all weekend) ages from the first time that
   value was seen, not from its own timestamp.
3. robust z (MAD) across >= 3 candidates, |z| > 3.5 rejected.
4. hard band: > 0.75 % from the reference rejected. With only two spot
   sources that disagree, the basis-adjusted proxy (if calibrated) decides;
   otherwise both are kept and the snapshot is flagged ``disputed``.

Status: ``live`` (newest accepted quote < 30 s), ``delayed`` (< 15 min),
``stale`` (older or nothing). An old price is never reported as live.
"""
from __future__ import annotations

import math
import statistics
import time
from collections import deque
from functools import lru_cache
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Callable

LIVE_S = 30.0
DELAYED_S = 15 * 60.0
HARD_BAND = 0.0075
MAD_Z = 3.5
BASIS_WINDOW_S = 6 * 3600.0
BASIS_MAX_AGE_S = 72 * 3600.0
MIN_PRICE, MAX_PRICE = 100.0, 100_000.0


@dataclass
class SourceState:
    name: str
    kind: str  # spot | proxy
    price: float | None = None
    bid: float | None = None
    ask: float | None = None
    source_ts: float | None = None  # seconds since epoch reported by the source
    value_since: float | None = None  # first local time this value was seen
    received: float | None = None
    updates: int = 0
    rejected: int = 0
    errors: int = 0
    reconnects: int = 0
    last_error: str | None = None
    last_error_at: float | None = None
    last_reject_reason: str | None = None
    connected: bool | None = None  # websockets only

    def effective_ts(self) -> float | None:
        """Oldest of: the source's own timestamp, the first local sighting of
        the current value, and the local receive time."""
        if self.received is None:
            return None
        ts = self.source_ts if self.source_ts is not None else self.received
        if self.value_since is not None:
            ts = min(ts, self.value_since)
        return min(ts, self.received)


def status_for_age(age: float | None) -> str:
    if age is None:
        return "stale"
    if age < LIVE_S:
        return "live"
    if age < DELAYED_S:
        return "delayed"
    return "stale"


def last_market_close(now: float) -> float:
    """Most recent moment the spot market closed (for capping quote ages
    while it is closed)."""
    return _last_close_minute(int(now // 60))


@lru_cache(maxsize=64)
def _last_close_minute(minute: int) -> float:
    now = minute * 60.0
    t = minute * 60
    for _ in range(4 * 24 * 60):
        if spot_market_open(t - 60) and not spot_market_open(t):
            return float(t)
        t -= 60
    return now


try:
    from zoneinfo import ZoneInfo
    _ET = ZoneInfo("America/New_York")
except Exception:  # noqa: BLE001 - no tz database: fixed EST offset
    _ET = timezone(timedelta(hours=-5))


def spot_market_open(now: float) -> bool:
    """XAU/USD OTC hours in New York time: Sunday 18:00 to Friday 17:00 ET,
    with a daily 17:00-18:00 ET break (DST-aware). Used to label the
    market and to cap quote ages while it is closed."""
    d = datetime.fromtimestamp(now, tz=_ET)
    wd, h = d.weekday(), d.hour + d.minute / 60
    if wd == 5:
        return False
    if wd == 4 and h >= 17:
        return False
    if wd == 6 and h < 18:
        return False
    return not (17 <= h < 18)


class Aggregator:
    def __init__(self, spot: list[str], proxy: list[str], clock: Callable[[], float] = time.time):
        self.clock = clock
        self.sources: dict[str, SourceState] = {}
        for n in spot:
            self.sources[n] = SourceState(n, "spot")
        for n in proxy:
            self.sources[n] = SourceState(n, "proxy")
        self._basis: deque[tuple[float, float]] = deque(maxlen=2000)
        self.last_consensus: dict | None = None
        self.reference_daily: tuple[float, float] | None = None  # (price, ts) e.g. currency-api XAU

    # -- ingestion -------------------------------------------------------
    def update(self, name: str, price: float | None, source_ts: float | None = None,
               bid: float | None = None, ask: float | None = None) -> bool:
        s = self.sources[name]
        now = self.clock()
        if bid and ask and (price is None):
            price = (bid + ask) / 2
        reason = None
        if price is None or not isinstance(price, (int, float)) or not math.isfinite(price):
            reason = "not_a_number"
        elif not (MIN_PRICE < price < MAX_PRICE):
            reason = "out_of_range"
        elif source_ts is not None and source_ts > now + 5:
            reason = "future_timestamp"
        elif bid and ask and ask < bid:
            reason = "crossed_quote"
        if reason:
            s.rejected += 1
            s.last_reject_reason = reason
            return False
        if s.price is None or abs(price - s.price) > 1e-9:
            s.value_since = now
        s.price, s.bid, s.ask = float(price), bid, ask
        s.source_ts = source_ts
        s.received = now
        s.updates += 1
        if s.kind == "proxy":
            self._sample_basis(s, now)
        return True

    def error(self, name: str, msg: str) -> None:
        s = self.sources[name]
        s.errors += 1
        s.last_error = msg[:200]
        s.last_error_at = self.clock()

    def set_connected(self, name: str, connected: bool) -> None:
        s = self.sources[name]
        if connected and s.connected is False:
            s.reconnects += 1
        s.connected = connected

    def set_reference_daily(self, price: float, ts: float) -> None:
        self.reference_daily = (price, ts)

    # -- basis ----------------------------------------------------------
    def _sample_basis(self, proxy: SourceState, now: float) -> None:
        spot = self._spot_candidates(now, max_age=10.0)
        if not spot:
            return
        ref = statistics.median(q.price for q in spot)
        ratio = ref / proxy.price
        if 0.9 < ratio < 1.1:
            self._basis.append((now, ratio))

    def basis(self) -> tuple[float | None, int, float | None]:
        now = self.clock()
        recent = [r for t, r in self._basis if now - t <= BASIS_WINDOW_S]
        if not recent:
            # last known basis, if not too old (weekends: spot closed for ~49 h)
            older = [(t, r) for t, r in self._basis if now - t <= BASIS_MAX_AGE_S]
            if not older:
                return None, 0, None
            last_t = older[-1][0]
            window = [r for t, r in older if last_t - t <= BASIS_WINDOW_S]
            return statistics.median(window), len(window), now - last_t
        return statistics.median(recent), len(recent), now - self._basis[-1][0]

    def seed_basis(self, ratio: float, ts: float) -> None:
        """Restore a persisted basis after a restart."""
        if 0.9 < ratio < 1.1:
            self._basis.append((ts, ratio))

    # -- consensus --------------------------------------------------------
    def _ets(self, s: SourceState, now: float) -> float | None:
        ets = s.effective_ts()
        if ets is not None and s.kind == "spot" and not spot_market_open(now):
            ets = min(ets, last_market_close(now))
        return ets

    def _spot_candidates(self, now: float, max_age: float = DELAYED_S) -> list[SourceState]:
        out = []
        for s in self.sources.values():
            if s.kind != "spot" or s.price is None:
                continue
            ets = self._ets(s, now)
            if ets is not None and now - ets < max_age:
                out.append(s)
        return out

    def _proxy_adjusted(self, now: float) -> tuple[float | None, list[dict]]:
        b, _, _ = self.basis()
        rows, vals = [], []
        for s in self.sources.values():
            if s.kind != "proxy" or s.price is None:
                continue
            age = now - (s.received or 0)
            adj = s.price * b if b else None
            rows.append({"source": s.name, "raw": s.price, "adjusted": adj, "age_s": round(age, 1)})
            if adj is not None and age < LIVE_S:
                vals.append(adj)
        return (statistics.median(vals) if vals else None), rows

    def snapshot(self) -> dict:
        now = self.clock()
        cands = self._spot_candidates(now)
        rejected: dict[str, str] = {}
        proxy_ref, proxy_rows = self._proxy_adjusted(now)
        disputed = False
        if len(cands) >= 3:
            prices = [q.price for q in cands]
            med = statistics.median(prices)
            mad = statistics.median(abs(p - med) for p in prices)
            if mad > 0:
                keep = []
                for q in cands:
                    z = 0.6745 * (q.price - med) / mad
                    if abs(z) > MAD_Z and abs(q.price / med - 1) > HARD_BAND / 4:
                        rejected[q.name] = f"robust_z={z:.1f}"
                    else:
                        keep.append(q)
                cands = keep
        if cands:
            ref = statistics.median(q.price for q in cands)
            if len(cands) == 2 and abs(cands[0].price / cands[1].price - 1) > HARD_BAND:
                if proxy_ref is not None:
                    ref = proxy_ref
                else:
                    disputed = True
            keep = []
            for q in cands:
                if not disputed and abs(q.price / ref - 1) > HARD_BAND:
                    rejected[q.name] = f"band={100 * (q.price / ref - 1):+.2f}%"
                else:
                    keep.append(q)
            cands = keep
        for name in rejected:
            self.sources[name].last_reject_reason = rejected[name]

        if cands:
            price = statistics.median(q.price for q in cands)
            ts = max(self._ets(q, now) for q in cands)
            bids = [q.bid for q in cands if q.bid]
            asks = [q.ask for q in cands if q.ask]
            snap = {
                "price": price,
                "bid": statistics.median(bids) if bids else None,
                "ask": statistics.median(asks) if asks else None,
                "ts": ts,
                "sources_used": sorted(q.name for q in cands),
            }
            self.last_consensus = dict(snap)
        elif self.last_consensus:
            snap = dict(self.last_consensus)
            snap["sources_used"] = []
        elif any(q.kind == "spot" and q.price for q in self.sources.values()):
            # nothing fresh (e.g. after a restart while the market is closed):
            # last known spot quotes, reported with their true (old) age
            old = [q for q in self.sources.values() if q.kind == "spot" and q.price]
            med = statistics.median(q.price for q in old)
            old = [q for q in old if abs(q.price / med - 1) <= HARD_BAND] or old
            snap = {"price": statistics.median(q.price for q in old), "bid": None, "ask": None,
                    "ts": max(self._ets(q, now) for q in old), "sources_used": []}
        else:
            snap = {"price": None, "bid": None, "ask": None, "ts": None, "sources_used": []}

        age = None if snap["ts"] is None else max(0.0, now - snap["ts"])
        status = status_for_age(age)
        b, bn, b_age = self.basis()
        cross = {}
        if proxy_ref is not None and snap["price"]:
            cross["proxy_adjusted_diff_pct"] = round(100 * (proxy_ref / snap["price"] - 1), 3)
        if self.reference_daily and snap["price"]:
            rp, rts = self.reference_daily
            cross["daily_reference_diff_pct"] = round(100 * (rp / snap["price"] - 1), 3)
            cross["daily_reference_age_h"] = round((now - rts) / 3600, 1)
        market_open = spot_market_open(now)
        indicative = None
        if status != "live" and proxy_ref is not None:
            indicative = {"price": proxy_ref, "basis": b, "basis_samples": bn,
                          "basis_age_s": None if b_age is None else round(b_age),
                          "note": "PAXG basis-adjusted; not a spot quote"}
        return {
            "price": snap["price"],
            "bid": snap["bid"],
            "ask": snap["ask"],
            "ts": snap["ts"],
            "age_s": None if age is None else round(age, 1),
            "status": status,
            "market": "open" if market_open else "closed",
            "disputed": disputed,
            "sources_used": snap["sources_used"],
            "rejected": rejected,
            "basis": {"ratio": b, "samples": bn, "age_s": None if b_age is None else round(b_age)},
            "cross_check": cross,
            "indicative": indicative,
            "proxies": proxy_rows,
        }

    def health(self) -> list[dict]:
        now = self.clock()
        out = []
        for s in self.sources.values():
            ets = self._ets(s, now)
            age = None if ets is None else round(now - ets, 1)
            if s.price is None:
                st = "down"
            elif s.kind == "proxy":
                st = "ok" if (now - (s.received or 0)) < LIVE_S else "stale"
                if s.connected is False:
                    st = "down"
            else:
                st = {"live": "ok", "delayed": "delayed", "stale": "stale"}[status_for_age(age)]
            if s.last_error_at and (s.received is None or s.last_error_at > s.received) and now - s.last_error_at < 120:
                st = "error" if s.price is None or st != "ok" else st
            out.append({
                "source": s.name, "kind": s.kind, "status": st, "price": s.price,
                "age_s": age, "updates": s.updates, "rejected": s.rejected,
                "last_reject_reason": s.last_reject_reason, "errors": s.errors,
                "last_error": s.last_error, "connected": s.connected, "reconnects": s.reconnects,
            })
        return out
