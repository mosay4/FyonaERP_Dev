"""Gold service entry point.

    python -m gold.service --state /var/lib/fyona-gold --host 127.0.0.1 --port 18995

Single process: live ingestion (pollers + WebSockets), periodic history /
macro / news refresh, engine scoring every few minutes, daily retrain in a
niced subprocess, and the localhost HTTP API (gold/api.py).
"""
from __future__ import annotations

import argparse
import asyncio
import logging
import os
import signal
import statistics
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import httpx

from . import events as events_mod
from . import history as H
from . import sources
from .aggregator import Aggregator
from .api import GoldApp, serve
from .store import Store

log = logging.getLogger("gold.service")

SPOT = ["swissquote", "goldapi"]
PROXY = ["binance_paxg", "kraken_paxg"]


class Service:
    def __init__(self, state_dir: str, host: str, port: int, allow_noncommercial: bool = False,
                 score_every: float = 180, retrain_every: float = 86400, gdelt: bool = True):
        self.dir = Path(state_dir)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.store = Store.in_state(self.dir)
        self.agg = Aggregator(SPOT, PROXY)
        self.state: dict = {"started": time.time(), "tasks": {}}
        self.app = GoldApp(self.store, self.agg, self.state)
        self.host, self.port = host, port
        self.allow_nc = allow_noncommercial
        self.score_every, self.retrain_every = score_every, retrain_every
        self.gdelt = gdelt
        self.trained = None
        self._basis_today: list[float] = []
        bd = self.store.get("basis_daily", {}) or {}
        if bd:
            d = max(bd)
            self.agg.seed_basis(bd[d], datetime.fromisoformat(d).replace(tzinfo=timezone.utc).timestamp())
        fx = self.store.get("fx_latest")
        if fx:
            self.state["fx"] = fx
        self.state["analysis"] = self.store.get("analysis_latest")

    def _task_ok(self, name: str, info=None):
        self.state["tasks"][name] = {"ok": True, "at": time.time(), "info": info}

    def _task_err(self, name: str, e: Exception):
        self.state["tasks"][name] = {"ok": False, "at": time.time(), "error": f"{type(e).__name__}: {e!s:.150}"}
        log.warning("task %s failed: %s", name, e)

    async def every(self, name: str, seconds: float, fn, first_delay: float = 0):
        await asyncio.sleep(first_delay)
        while True:
            try:
                self._task_ok(name, await fn())
            except asyncio.CancelledError:
                raise
            except Exception as e:  # noqa: BLE001
                self._task_err(name, e)
            await asyncio.sleep(seconds)

    # -- periodic jobs ---------------------------------------------------------
    async def fx_latest(self):
        async with httpx.AsyncClient(follow_redirects=True) as c:
            p = await H.fetch_fx(c, "latest")
        if not p:
            raise RuntimeError("fx unavailable")
        rates = H.store_fx_payload(self.store, p)
        fx = {"date": p.get("date"), "rates": rates, "fetched": time.time()}
        self.state["fx"] = fx
        self.store.put("fx_latest", fx)
        if rates.get("XAU"):
            ts = datetime.fromisoformat(p["date"]).replace(tzinfo=timezone.utc).timestamp()
            self.agg.set_reference_daily(1 / rates["XAU"], ts)
        return {"date": p.get("date"), "count": len(rates)}

    async def paxg(self):
        async with httpx.AsyncClient(follow_redirects=True) as c:
            return await H.refresh_paxg(self.store, c)

    async def slow_history(self):
        async with httpx.AsyncClient(follow_redirects=True) as c:
            out = {"fx_days": await H.refresh_fx_history(self.store, c),
                   "freegold": await H.refresh_freegold(self.store, c, self.allow_nc)}
        self.store.put("history_refresh", {"at": time.time(), "result": out})
        return out

    async def fred(self):
        async with httpx.AsyncClient(follow_redirects=True) as c:
            res = await H.refresh_fred(self.store, c)
        new = [s for s, v in res.items() if isinstance(v, dict) and v.get("new_obs")
               and s in ("CPIAUCSL", "FEDFUNDS")]
        if new and self.store.get("fred_seen"):  # not on the very first download
            events_mod.emit(self.store, events_mod.detect(None, None, None, None, None, macro_new=new))
        self.store.put("fred_seen", True)
        return res

    async def gdelt_job(self):
        async with httpx.AsyncClient(follow_redirects=True) as c:
            res = await H.refresh_gdelt(self.store, c)
        if not any(isinstance(v, int) for v in res.values()):
            raise RuntimeError(f"gdelt: {res}")
        return res

    async def record(self):
        """Every minute: tick (only when live) and basis sample for today."""
        s = self.agg.snapshot()
        if s["price"] and s["ts"] and not self.store.get("basis_daily"):
            self._bootstrap_basis(s)
        if s["status"] == "live" and s["price"]:
            self.store.add_tick(int(time.time() * 1000), s["price"], s["status"])
            b, n, age = self.agg.basis()
            if b and age is not None and age < 120:
                self._basis_today.append(b)
                if len(self._basis_today) % 10 == 1:
                    day = datetime.now(timezone.utc).date().isoformat()
                    H.record_basis(self.store, day, statistics.median(self._basis_today[-600:]))
        return {"status": s["status"]}

    def _bootstrap_basis(self, s: dict) -> None:
        """Spot closed (e.g. weekend start-up): measure the basis once from the
        last spot quote vs. the PAXG 5m candle at the same time."""
        t_ms = int(s["ts"] * 1000)
        rows = [r for r in self.store.intraday("5m", t_ms - 600_000) if r[0] <= t_ms]
        if rows and t_ms - rows[-1][0] <= 600_000:
            ratio = s["price"] / rows[-1][4]
            if 0.9 < ratio < 1.1:
                day = datetime.fromtimestamp(s["ts"], timezone.utc).date().isoformat()
                H.record_basis(self.store, day, ratio)
                self.agg.seed_basis(ratio, s["ts"])
                log.info("basis bootstrapped from last spot quote: %.5f (%s)", ratio, day)

    async def retrain(self):
        mp = self.dir / "models.pkl"
        if mp.exists() and time.time() - mp.stat().st_mtime < self.retrain_every * 0.9:
            return {"skipped": "fresh"}
        if len(self.store.daily("paxg")) < 600:
            return {"skipped": "not_enough_history"}
        cmd = ["nice", "-n", "10", sys.executable, "-m", "gold.engine.train", "--state", str(self.dir), "--nice", "0"]
        proc = await asyncio.create_subprocess_exec(*cmd, cwd=str(Path(__file__).resolve().parent.parent),
                                                    stdout=asyncio.subprocess.DEVNULL,
                                                    stderr=asyncio.subprocess.PIPE)
        _, err = await proc.communicate()
        if proc.returncode != 0:
            raise RuntimeError(f"train exited {proc.returncode}: {err.decode()[-300:]}")
        self.trained = None
        return {"trained": True}

    async def score(self):
        from .engine import analysis as A
        if self.trained is None:
            self.trained = A.load(self.dir / "models.pkl")
        snap = self.agg.snapshot()

        def work():
            rows, macro = A.load_inputs(self.store)
            news = A.news_state(self.store)
            return A.score(self.trained, rows, macro, snap, news), rows, news

        prev = self.state.get("analysis")
        res, rows, news = await asyncio.to_thread(work)
        self.state["analysis"] = res
        self.store.put("analysis_latest", res)
        prev_close = rows[-1]["close"] if rows and rows[-1]["date"] < datetime.now(timezone.utc).date().isoformat() else (
            rows[-2]["close"] if len(rows) > 1 else None)
        lb = self.agg.basis()[0]
        if prev_close and lb and rows[-1].get("basis"):
            prev_close *= lb / rows[-1]["basis"]  # same basis as the live spot price
        vol = (res.get("risk") or {}).get("ewma_vol_annualized")
        dv = vol / (252 ** 0.5) if vol else None
        # the live price is compared against the basis-adjusted previous close
        emitted = events_mod.emit(self.store, events_mod.detect(prev, res, snap, prev_close, dv, news))
        return {"emitted": len(emitted)}

    # -- main ------------------------------------------------------------------
    async def run(self, duration: float | None = None):
        server = await serve(self.app, self.host, self.port)
        log.info("gold service listening on %s:%s", self.host, self.port)
        client = httpx.AsyncClient(follow_redirects=True)
        tasks = [
            asyncio.create_task(sources.poll(self.agg, "swissquote", sources.SWISSQUOTE,
                                             sources.parse_swissquote, 5, client)),
            asyncio.create_task(sources.poll(self.agg, "goldapi", sources.GOLDAPI,
                                             sources.parse_goldapi, 10, client)),
            asyncio.create_task(sources.binance_ws(self.agg)),
            asyncio.create_task(sources.kraken_ws(self.agg)),
            asyncio.create_task(self.every("fx_latest", 3600, self.fx_latest)),
            asyncio.create_task(self.every("record", 60, self.record, 20)),
            asyncio.create_task(self.every("paxg", 600, self.paxg, 2)),
            asyncio.create_task(self.every("fred", 6 * 3600, self.fred, 15)),
            asyncio.create_task(self.every("slow_history", 24 * 3600, self.slow_history, 30)),
            asyncio.create_task(self.every("retrain", 3600, self.retrain, 90)),
            asyncio.create_task(self.every("score", self.score_every, self.score, 45)),
        ]
        if self.gdelt:
            tasks.append(asyncio.create_task(self.every("gdelt", 3600, self.gdelt_job, 60)))
        stop = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, stop.set)
            except NotImplementedError:  # pragma: no cover
                pass
        try:
            if duration:
                await asyncio.wait_for(stop.wait(), duration)
            else:
                await stop.wait()
        except asyncio.TimeoutError:
            pass
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        server.close()
        await server.wait_closed()
        await client.aclose()
        self.store.close()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="FYONA gold service")
    ap.add_argument("--state", required=True, help="state directory (SQLite, models)")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=18995)
    ap.add_argument("--allow-noncommercial-history", action="store_true",
                    help="also keep freegoldapi records marked non-commercial (Yahoo/MeasuringWorth)")
    ap.add_argument("--score-every", type=float, default=180)
    ap.add_argument("--no-gdelt", action="store_true")
    ap.add_argument("--duration", type=float, default=None, help="stop after N seconds (testing)")
    ap.add_argument("--nice", type=int, default=5)
    a = ap.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)
    if a.nice:
        try:
            os.nice(a.nice)
        except OSError:
            pass
    svc = Service(a.state, a.host, a.port, a.allow_noncommercial_history, a.score_every, gdelt=not a.no_gdelt)
    asyncio.run(svc.run(a.duration))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
