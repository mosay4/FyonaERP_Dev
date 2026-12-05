"""Training (daily, in a niced subprocess) and live scoring of the engine.

The confidence the app shows is the CALIBRATED out-of-sample probability of
the predicted direction, alongside the model's measured walk-forward hit
rate. The engine ABSTAINS (direction ``none``) when any of these holds:

* the chosen model is the baseline, or its evaluation-period accuracy is not
  significantly above the baseline (one-sided binomial p >= 0.05);
* |p - 0.5| < MIN_EDGE (weak signal);
* data are stale (no daily candle in the last 4 days, or live spot price
  stale while the market is open);
* regime check fails (volatility > 2.5x its 1-year median, or a key feature
  more than 6 training standard deviations away).
"""
from __future__ import annotations

import math
import pickle
import time
from datetime import date, datetime, timezone
from pathlib import Path

import numpy as np

from . import features as feat
from . import indicators as ind
from .models import MODELS, Platt
from .reasons import reason
from .walkforward import evaluate, significant

MIN_EDGE = 0.05
ALPHA = 0.05
REGIME_COLS = ["mom21", "mom63", "vol21", "d_realyield21", "d_usd21", "rsi14"]
MODEL_BY_NAME = {M.name: M for M in MODELS}
DISCLAIMER = {
    "ar": "تحليل آلي إحصائي وليس نصيحة مالية؛ الأداء السابق لا يضمن النتائج المستقبلية.",
    "en": "Automated statistical analysis, not financial advice; past performance does not guarantee future results.",
}


def load_inputs(store):
    from ..history import adjusted_daily
    rows = adjusted_daily(store)
    macro = {s: store.macro(s) for s in ("DFII10", "DTWEXBGS", "T10YIE", "CPIAUCSL", "FEDFUNDS")}
    return rows, macro


def _strip(ev: dict) -> dict:
    return {k: v for k, v in ev.items() if not k.startswith("_")}


def train(rows: list[dict], macro: dict, min_train: int = 500, step: int = 21) -> dict:
    F = feat.build(rows, macro)
    X, names, dates = F["X"], F["names"], F["dates"]
    out = {"trained_at": time.time(), "rows": len(rows), "from": dates[0] if dates else None,
           "to": dates[-1] if dates else None, "names": names, "horizons": {}}
    for hk, hn in feat.HORIZONS.items():
        y = F["y"][hk]
        ev = evaluate(X, y, names, dates, hn, min_train=min_train, step=step)
        if "error" in ev:
            out["horizons"][hk] = {"error": ev["error"]}
            continue
        chosen = ev["chosen"]
        lab = ~np.isnan(y)
        model = MODEL_BY_NAME[chosen]().fit(X[lab], y[lab], names)
        Z = X[lab][:, [names.index(c) for c in REGIME_COLS]]
        out["horizons"][hk] = {
            "trading_days": hn,
            "evaluation": _strip(ev),
            "significant": significant(ev, ALPHA),
            "model": model,
            "platt": ev["platt"],
            "regime_mu": np.nanmean(Z, axis=0).tolist(),
            "regime_sd": np.nanstd(Z, axis=0).tolist(),
        }
    return out


def save(trained: dict, path: Path) -> None:
    tmp = path.with_suffix(".tmp")
    with open(tmp, "wb") as fh:
        pickle.dump(trained, fh)
    tmp.replace(path)


def load(path: Path) -> dict | None:
    try:
        with open(path, "rb") as fh:
            return pickle.load(fh)
    except (OSError, pickle.PickleError, EOFError):
        return None


def report(trained: dict) -> dict:
    """JSON-safe backtest report (no model objects)."""
    out = {k: v for k, v in trained.items() if k != "horizons"}
    out.pop("names", None)
    out["horizons"] = {}
    for hk, h in trained["horizons"].items():
        if "error" in h:
            out["horizons"][hk] = h
            continue
        ev = h["evaluation"]
        out["horizons"][hk] = {"chosen": ev["chosen"], "significant": h["significant"],
                               "oos_from": ev["oos_from"], "oos_to": ev["oos_to"],
                               "n_oos": ev["n_oos"], "models": ev["models"]}
    return out


# -- news ---------------------------------------------------------------------

def news_state(store) -> dict:
    out = {}
    for q in ("gold_price", "gold_macro"):
        vol = store.gdelt(q, "volume")
        tone = store.gdelt(q, "tone")
        if len(vol) > 48:
            v = np.array([x[1] for x in vol])
            last, prior = v[-24:].mean() if len(v) >= 24 else v[-1], v[:-24]
            sd = prior.std() or 1.0
            out[f"{q}_volume_z"] = round(float((last - prior.mean()) / sd), 2)
            out["asof"] = vol[-1][0]
        if len(tone) > 48:
            t = np.array([x[1] for x in tone])
            out[f"{q}_tone_24h"] = round(float(t[-24:].mean()), 3)
            out[f"{q}_tone_prior"] = round(float(t[:-24].mean()), 3)
    return out


# -- scoring ---------------------------------------------------------------------

def _with_live_bar(rows: list[dict], live_price: float | None, live_ts: float | None) -> list[dict]:
    if not rows or not live_price or not live_ts:
        return rows
    d = datetime.fromtimestamp(live_ts, timezone.utc).date()
    if d.weekday() >= 5 or d.isoformat() <= rows[-1]["date"]:
        return rows
    prev = rows[-1]["close"]
    bar = {"date": d.isoformat(), "open": prev, "high": max(prev, live_price), "low": min(prev, live_price),
           "close": live_price, "volume_usd": rows[-1].get("volume_usd"), "provisional": True}
    return rows + [bar]


def score(trained: dict | None, rows: list[dict], macro: dict, live: dict | None = None,
          news: dict | None = None, now: float | None = None) -> dict:
    now = now or time.time()
    live = live or {}
    if not rows:
        return {"available": False, "reason": "no_history", "generated_at": now}
    rows = _with_live_bar(rows, live.get("price") if live.get("status") != "stale" else None, live.get("ts"))
    F = feat.build(rows, macro)
    f = {k: v[-1] for k, v in F["features"].items()}
    c, h, l = F["close"], F["high"], F["low"]
    atr_now = float(F["atr"][-1]) if not np.isnan(F["atr"][-1]) else float(c[-1] * 0.01)
    levels = ind.support_resistance(h, l, c, atr_now)
    vol21 = F["features"]["vol21"]
    hist = vol21[-756:]
    hist = hist[~np.isnan(hist)]
    pct = float((hist <= vol21[-1]).mean()) if len(hist) and not np.isnan(vol21[-1]) else None
    risk_level = None if pct is None else ("low" if pct < 0.4 else "medium" if pct < 0.8 else "high")
    risk = {"level": risk_level,
            "vol_annualized": None if np.isnan(f["vol21"]) else round(float(f["vol21"] * math.sqrt(252)), 4),
            "ewma_vol_annualized": None if np.isnan(f["ewma_vol"]) else round(float(f["ewma_vol"] * math.sqrt(252)), 4),
            "vol_percentile_3y": None if pct is None else round(pct, 3),
            "vol_ratio_1y": None if np.isnan(f["vol_ratio"]) else round(float(f["vol_ratio"]), 3),
            "drawdown_1y": None if np.isnan(f["dd252"]) else round(float(f["dd252"]), 4)}

    last_date = rows[-1]["date"]
    hist_age_days = (datetime.fromtimestamp(now, timezone.utc).date() - date.fromisoformat(last_date)).days
    market_open = live.get("market", "open") == "open"
    stale = hist_age_days > 4 or (market_open and live.get("status") == "stale")

    # reasons (informational, model-independent)
    rs = []
    trend = np.nanmean(np.sign([f["mom21"], f["mom63"], f["mom126"], f["mom252"]]))
    if not np.isnan(trend) and abs(trend) >= 0.5:
        rs.append(reason("TREND_UP" if trend > 0 else "TREND_DOWN", abs(trend),
                         mom63=round(float(f["mom63"]), 4)))
    if not np.isnan(f["rsi14"]):
        if f["rsi14"] > 70:
            rs.append(reason("RSI_OVERBOUGHT", (f["rsi14"] - 70) / 15 + 0.5, rsi=round(float(f["rsi14"]), 1)))
        elif f["rsi14"] < 30:
            rs.append(reason("RSI_OVERSOLD", (30 - f["rsi14"]) / 15 + 0.5, rsi=round(float(f["rsi14"]), 1)))
    if not np.isnan(f["d_realyield21"]) and abs(f["d_realyield21"]) >= 0.1:
        rs.append(reason("REAL_YIELD_FALLING" if f["d_realyield21"] < 0 else "REAL_YIELD_RISING",
                         abs(f["d_realyield21"]) / 0.25, change_21d=round(float(f["d_realyield21"]), 3)))
    if not np.isnan(f["d_usd21"]) and abs(f["d_usd21"]) >= 0.01:
        rs.append(reason("USD_WEAK" if f["d_usd21"] < 0 else "USD_STRONG", abs(f["d_usd21"]) / 0.02,
                         change_21d=round(float(f["d_usd21"]), 4)))
    if risk_level == "high":
        rs.append(reason("VOL_HIGH", 0.6 + (pct or 0) - 0.8, vol=risk["vol_annualized"]))
    elif risk_level == "low":
        rs.append(reason("VOL_LOW", 0.2))
    if levels["resistance"] and (levels["resistance"][0]["level"] - c[-1]) < 0.75 * atr_now:
        rs.append(reason("NEAR_RESISTANCE", 0.7, level=levels["resistance"][0]["level"]))
    if levels["support"] and (c[-1] - levels["support"][0]["level"]) < 0.75 * atr_now:
        rs.append(reason("NEAR_SUPPORT", 0.7, level=levels["support"][0]["level"]))
    if not np.isnan(f["dd252"]) and f["dd252"] < -0.1:
        rs.append(reason("DRAWDOWN", abs(f["dd252"]) * 3, drawdown=round(float(f["dd252"]), 4)))
    news = news or {}
    nz = max([v for k, v in news.items() if k.endswith("_volume_z")] or [0])
    if nz >= 3:
        rs.append(reason("NEWS_SHOCK", nz / 3, volume_z=nz))
    tone = news.get("gold_macro_tone_24h")
    if tone is not None and news.get("gold_macro_tone_prior") is not None and tone < news["gold_macro_tone_prior"] - 1.5:
        rs.append(reason("NEWS_TONE_NEGATIVE", 0.6, tone=tone))
    if not market_open:
        rs.append(reason("MARKET_CLOSED", 0.1))
    rs.sort(key=lambda r: -r["weight"])

    horizons = {}
    X = F["X"]
    names = F["names"]
    for hk, hn in feat.HORIZONS.items():
        H = (trained or {}).get("horizons", {}).get(hk)
        if not H or "model" not in H:
            horizons[hk] = {"horizon": hk, "trading_days": hn, "direction": "none", "abstain": True,
                            "probability_up": None, "confidence": None,
                            "abstain_reasons": ["NO_TRAINED_MODEL"], "model": None}
            continue
        ev = H["evaluation"]
        chosen = ev["chosen"]
        e = ev["models"][chosen]["evaluation"]
        p_raw = float(H["model"].predict_proba(X[-1:])[0])
        p = float(Platt(*H["platt"])(np.array([p_raw]))[0])
        edge = abs(p - 0.5)
        ab = []
        if not H["significant"]:
            ab.append("MODEL_NOT_SIGNIFICANT")
        if edge < MIN_EDGE:
            ab.append("WEAK_SIGNAL")
        if stale:
            ab.append("DATA_STALE")
        z = [(f[cn] - mu) / sd for cn, mu, sd in zip(REGIME_COLS, H["regime_mu"], H["regime_sd"])
             if sd and not np.isnan(f[cn])]
        if (not np.isnan(f["vol_ratio"]) and f["vol_ratio"] > 2.5) or any(abs(v) > 6 for v in z):
            ab.append("REGIME_UNUSUAL")
        direction = "none" if ab else ("up" if p >= 0.5 else "down")
        bucket = next((b for b in e.get("hit_rate_by_edge", []) if b["min_edge"] <= edge < b["max_edge"]), None)
        horizons[hk] = {
            "horizon": hk, "trading_days": hn, "direction": direction, "abstain": bool(ab),
            "abstain_reasons": ab,
            "probability_up": round(p, 4),
            "confidence": None if ab else round(max(p, 1 - p), 4),
            "model": {
                "name": chosen,
                "oos": {k: e.get(k) for k in ("accuracy", "baseline_accuracy", "p_value", "brier",
                                               "brier_baseline", "log_loss", "n", "n_independent",
                                               "from", "to")},
                "oos_hit_rate_at_this_edge": bucket,
                "significant": H["significant"],
            },
        }
    top = []
    seen = set()
    for hz in horizons.values():
        for code in hz["abstain_reasons"]:
            if code in ("MODEL_NOT_SIGNIFICANT", "WEAK_SIGNAL", "DATA_STALE", "REGIME_UNUSUAL") and code not in seen:
                seen.add(code)
    if len(seen) and all(hz["abstain"] for hz in horizons.values()):
        for code in ("DATA_STALE", "REGIME_UNUSUAL", "MODEL_NOT_SIGNIFICANT", "WEAK_SIGNAL"):
            if code in seen:
                top.append(reason(code, 1.0))
    top = (top + rs)[:5]

    def r4(x, n=4):
        return None if x is None or (isinstance(x, float) and np.isnan(x)) else round(float(x), n)
    return {
        "available": True,
        "generated_at": now,
        "trained_at": (trained or {}).get("trained_at"),
        "price": round(float(c[-1]), 2),
        "price_basis": "live_provisional" if rows[-1].get("provisional") else "daily_close",
        "horizons": horizons,
        "risk": risk,
        "levels": levels,
        "indicators": {"rsi14": r4(f["rsi14"], 2), "macd_hist_pct": r4(f["macd_hist"] * 100),
                       "adx14": r4(f["adx14"], 2), "atr14": round(atr_now, 2),
                       "bollinger_pctb": r4(f["bb_pctb"]), "momentum_1m": r4(f["mom21"]),
                       "momentum_3m": r4(f["mom63"]), "momentum_12m": r4(f["mom252"]),
                       "dist_ma200": r4(f["dist_ma200"]), "liquidity_z": r4(f["liq_z"], 2),
                       "talib": ind.USE_TALIB},
        "macro": {"real_yield_10y": r4(f["realyield"], 3), "real_yield_change_21d": r4(f["d_realyield21"], 3),
                  "usd_index_change_21d": r4(f["d_usd21"]), "breakeven_change_21d": r4(f["d_breakeven21"], 3),
                  "cpi_yoy": r4(f["cpi_yoy"])},
        "news": news,
        "reasons": top,
        "data": {"last_daily_date": last_date, "history_age_days": hist_age_days,
                 "price_status": live.get("status"), "price_age_s": live.get("age_s"),
                 "market": live.get("market"), "stale": stale, "history_rows": len(rows)},
        "disclaimer": DISCLAIMER,
    }
