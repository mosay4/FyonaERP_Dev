"""Market events for alerts, with stable ids and per-kind cooldowns.

Kinds:
* ``big_move_up`` / ``big_move_down`` - live price vs. previous daily close
  beyond 2 daily standard deviations (EWMA vol), id ``big_move_<dir>:<date>``.
* ``trend_change`` - a horizon's direction flips between up and down (both
  non-abstaining), id ``trend_change:<h>:<dir>:<date>``.
* ``risk_up`` - risk level rises (low->medium/high, medium->high).
* ``opportunity`` - engine buy/sell signal on the 1w horizon (not abstaining).
* ``economic_event`` - GDELT news-volume shock (z >= 3) or a new FRED CPI /
  Fed-funds observation.

De-duplication: ids are deterministic (same event -> same id, stored once)
and each kind has a cooldown during which a new event of that kind is not
emitted.
"""
from __future__ import annotations

import time
from datetime import datetime, timezone

COOLDOWN_S = {"big_move_up": 6 * 3600, "big_move_down": 6 * 3600, "trend_change": 12 * 3600,
              "risk_up": 12 * 3600, "opportunity": 24 * 3600, "economic_event": 6 * 3600}
RISK_RANK = {"low": 0, "medium": 1, "high": 2}

TITLES = {
    "big_move_up": ("ارتفاع قوي في سعر الذهب", "Strong rise in gold price"),
    "big_move_down": ("هبوط قوي في سعر الذهب", "Sharp drop in gold price"),
    "trend_change": ("تغيّر اتجاه التحليل", "Analysis direction changed"),
    "risk_up": ("ارتفاع مستوى المخاطرة", "Risk level increased"),
    "opportunity": ("فرصة محتملة حسب التحليل", "Potential opportunity per analysis"),
    "economic_event": ("حدث اقتصادي مؤثر على الذهب", "Economic event relevant to gold"),
}


def _day(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).date().isoformat()


def make(kind: str, key: str, ts: float, severity: str, data: dict) -> dict:
    ar, en = TITLES[kind]
    return {"id": f"{kind}:{key}", "kind": kind, "ts": ts, "severity": severity,
            "title": {"ar": ar, "en": en}, "data": data}


def detect(prev_analysis: dict | None, analysis: dict | None, live: dict | None,
           prev_close: float | None, daily_vol: float | None, news: dict | None = None,
           macro_new: list[str] | None = None, now: float | None = None) -> list[dict]:
    now = now or time.time()
    day = _day(now)
    out = []
    live = live or {}
    if live.get("status") == "live" and live.get("price") and prev_close and daily_vol and daily_vol > 0:
        import math
        r = math.log(live["price"] / prev_close)
        z = r / daily_vol
        if abs(z) >= 2:
            k = "big_move_up" if z > 0 else "big_move_down"
            out.append(make(k, day, now, "high" if abs(z) >= 3 else "medium",
                            {"change_pct": round(100 * (math.exp(r) - 1), 2), "z": round(z, 2),
                             "price": live["price"], "prev_close": prev_close}))
    if analysis and analysis.get("available"):
        hz, phz = analysis.get("horizons", {}), (prev_analysis or {}).get("horizons", {})
        for h, cur in hz.items():
            prev = phz.get(h) or {}
            if cur.get("direction") in ("up", "down") and prev.get("direction") in ("up", "down") \
                    and cur["direction"] != prev["direction"]:
                out.append(make("trend_change", f"{h}:{cur['direction']}:{day}", now, "medium",
                                {"horizon": h, "from": prev["direction"], "to": cur["direction"],
                                 "confidence": cur.get("confidence")}))
        r_now = (analysis.get("risk") or {}).get("level")
        r_prev = ((prev_analysis or {}).get("risk") or {}).get("level")
        if r_now in RISK_RANK and r_prev in RISK_RANK and RISK_RANK[r_now] > RISK_RANK[r_prev]:
            out.append(make("risk_up", f"{r_now}:{day}", now, "high" if r_now == "high" else "medium",
                            {"from": r_prev, "to": r_now, "vol": analysis["risk"].get("vol_annualized")}))
        w = hz.get("1w") or {}
        if w.get("direction") in ("up", "down"):
            out.append(make("opportunity", f"1w:{w['direction']}:{day}", now, "medium",
                            {"signal": "buy" if w["direction"] == "up" else "sell",
                             "confidence": w.get("confidence"), "horizon": "1w"}))
    news = news or {}
    for q in ("gold_price", "gold_macro"):
        z = news.get(f"{q}_volume_z")
        if z is not None and z >= 3:
            out.append(make("economic_event", f"news:{q}:{day}", now, "medium",
                            {"source": "gdelt", "query": q, "volume_z": z}))
    for series in macro_new or []:
        out.append(make("economic_event", f"macro:{series}:{day}", now, "low",
                        {"source": "fred", "series": series}))
    return out


def emit(store, candidates: list[dict], now: float | None = None) -> list[dict]:
    """Store new events, honouring ids (dedupe) and per-kind cooldowns."""
    now = now or time.time()
    emitted = []
    for ev in candidates:
        last = store.last_event_ts(ev["kind"])
        if last is not None and now - last < COOLDOWN_S.get(ev["kind"], 3600):
            continue
        if store.add_event(ev):
            emitted.append(ev)
    return emitted
