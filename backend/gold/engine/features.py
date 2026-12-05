"""Feature matrix for the daily gold engine (no look-ahead).

Evidence used to choose features (short literature notes):

* Time-series momentum: Moskowitz, Ooi & Pedersen (2012, JFE) find 1-12
  month own-return momentum across futures incl. gold; Hurst, Ooi & Pedersen
  (2017) "A Century of Evidence on Trend-Following". -> mom21/63/126/252.
* Real yields & USD: Erb & Harvey (2013, "The Golden Dilemma") and
  Baur & McDermott (2010) document gold's negative relation with US real
  rates and the dollar. -> changes in DFII10 (TIPS 10y), broad USD index,
  breakevens (T10YIE).
* Volatility clustering: gold returns show GARCH-type persistence
  (e.g. Tully & Lucey 2007). -> realized vol, EWMA vol, vol regime ratio.
* Short-horizon mean reversion / overreaction around extremes is weak and
  unstable; RSI/Bollinger-type features are included but must earn their
  place out-of-sample.
* Daily direction of gold is close to a random walk; published OOS hit rates
  for 1-day direction are typically ~50-55 %. Anything far above that in a
  backtest should be treated as a bug/leak.

Publication lags enforced (value for date d is only used on later dates):
DFII10 / T10YIE: strictly earlier dates (H.15 is published next day).
DTWEXBGS: >= 8 calendar days earlier (H.10 is released weekly).
CPIAUCSL / FEDFUNDS (monthly, dated 1st of month): >= 45 days earlier.
Support/resistance pivots are used only once confirmed (w bars later).
"""
from __future__ import annotations

from bisect import bisect_right
from datetime import date, timedelta

import numpy as np

from . import indicators as ind

HORIZONS = {"1d": 1, "1w": 5, "1m": 21}

MACRO_LAG_DAYS = {"DFII10": 1, "T10YIE": 1, "DTWEXBGS": 8, "CPIAUCSL": 45, "FEDFUNDS": 45}


def _asof(series: list[tuple[str, float]], dates: list[str], lag_days: int) -> np.ndarray:
    """Value of ``series`` known on each date (latest obs with obs_date <= d - lag)."""
    if not series:
        return np.full(len(dates), np.nan)
    sd = [s[0] for s in series]
    sv = [s[1] for s in series]
    out = np.full(len(dates), np.nan)
    for i, d in enumerate(dates):
        cutoff = (date.fromisoformat(d) - timedelta(days=lag_days)).isoformat()
        j = bisect_right(sd, cutoff) - 1
        if j >= 0:
            out[i] = sv[j]
    return out


def _lagdiff(x: np.ndarray, n: int) -> np.ndarray:
    out = np.full(len(x), np.nan)
    out[n:] = x[n:] - x[:-n]
    return out


def _sr_distance(h, l, c, atr, w=5, lookback=250):
    """Distance (in ATRs) to nearest confirmed support below / resistance above."""
    n = len(c)
    ph = np.array([i for i in range(w, n - w) if h[i] == h[i - w:i + w + 1].max()], dtype=int)
    pl = np.array([i for i in range(w, n - w) if l[i] == l[i - w:i + w + 1].min()], dtype=int)
    ds, dr = np.full(n, np.nan), np.full(n, np.nan)
    for t in range(n):
        if np.isnan(atr[t]) or atr[t] <= 0:
            continue
        lo_i, hi_i = t - lookback, t - w  # confirmed only
        lv = np.concatenate([h[ph[(ph >= lo_i) & (ph <= hi_i)]], l[pl[(pl >= lo_i) & (pl <= hi_i)]]])
        if lv.size == 0:
            continue
        below, above = lv[lv < c[t]], lv[lv > c[t]]
        ds[t] = (c[t] - below.max()) / atr[t] if below.size else 10.0
        dr[t] = (above.min() - c[t]) / atr[t] if above.size else 10.0
    return np.minimum(ds, 10.0), np.minimum(dr, 10.0)


def build(rows: list[dict], macro: dict[str, list[tuple[str, float]]] | None = None) -> dict:
    macro = macro or {}
    dates = [r["date"] for r in rows]
    o = np.array([r["open"] for r in rows], float)
    h = np.array([r["high"] for r in rows], float)
    l = np.array([r["low"] for r in rows], float)
    c = np.array([r["close"] for r in rows], float)
    v = np.array([r.get("volume_usd") or np.nan for r in rows], float)
    lc = np.log(c)
    r1 = ind.log_returns(c)
    f: dict[str, np.ndarray] = {}
    f["r1"] = r1
    for n in (5, 21, 63, 126, 252):
        m = np.full(len(c), np.nan)
        m[n:] = lc[n:] - lc[:-n]
        f[f"mom{n}"] = m
    f["rsi14"] = ind.rsi(c, 14)
    _, _, hist = ind.macd(c)
    f["macd_hist"] = hist / c
    atr = ind.atr(h, l, c, 14)
    f["atr_pct"] = atr / c
    up, mid, lo = ind.bollinger(c, 20, 2.0)
    with np.errstate(divide="ignore", invalid="ignore"):
        f["bb_pctb"] = (c - lo) / (up - lo)
        f["bb_width"] = (up - lo) / mid
    adx, pdi, ndi = ind.adx(h, l, c, 14)
    f["adx14"] = adx
    f["di_diff"] = pdi - ndi
    f["sr_sup_atr"], f["sr_res_atr"] = _sr_distance(h, l, c, atr)
    vol21 = ind.rolling_std(r1, 21)
    f["vol21"] = vol21
    f["ewma_vol"] = ind.ewma_vol(r1)
    med = np.full(len(c), np.nan)
    for i in range(126, len(c)):
        med[i] = np.nanmedian(vol21[max(0, i - 251):i + 1])
    f["vol_ratio"] = vol21 / med
    f["dd252"] = ind.drawdown(c, 252)
    ma50, ma200 = ind.rolling_mean(c, 50), ind.rolling_mean(c, 200)
    f["dist_ma50"] = c / ma50 - 1
    f["dist_ma200"] = c / ma200 - 1
    lv = np.log(np.where(v > 0, v, np.nan))
    m60, s60 = np.full(len(c), np.nan), np.full(len(c), np.nan)
    for i in range(60, len(c)):
        w = lv[i - 59:i + 1]
        w = w[~np.isnan(w)]
        if len(w) > 20:
            m60[i], s60[i] = w.mean(), w.std()
    with np.errstate(divide="ignore", invalid="ignore"):
        f["liq_z"] = (lv - m60) / s60
    ry = _asof(macro.get("DFII10", []), dates, MACRO_LAG_DAYS["DFII10"])
    usd = _asof(macro.get("DTWEXBGS", []), dates, MACRO_LAG_DAYS["DTWEXBGS"])
    be = _asof(macro.get("T10YIE", []), dates, MACRO_LAG_DAYS["T10YIE"])
    cpi = _asof(macro.get("CPIAUCSL", []), dates, MACRO_LAG_DAYS["CPIAUCSL"])
    ff = _asof(macro.get("FEDFUNDS", []), dates, MACRO_LAG_DAYS["FEDFUNDS"])
    f["d_realyield5"] = _lagdiff(ry, 5)
    f["d_realyield21"] = _lagdiff(ry, 21)
    with np.errstate(divide="ignore", invalid="ignore"):
        f["d_usd21"] = np.log(usd) - np.log(np.roll(usd, 21))
    f["d_usd21"][:21] = np.nan
    f["d_breakeven21"] = _lagdiff(be, 21)
    with np.errstate(divide="ignore", invalid="ignore"):
        f["cpi_yoy"] = cpi / np.roll(cpi, 252) - 1
    f["cpi_yoy"][:252] = np.nan
    f["d_fedfunds63"] = _lagdiff(ff, 63)
    f["realyield"] = ry
    names = list(f)
    X = np.column_stack([f[k] for k in names])
    y = {}
    for hk, hn in HORIZONS.items():
        t = np.full(len(c), np.nan)
        t[:-hn] = (c[hn:] > c[:-hn]).astype(float)
        y[hk] = t
    return {"dates": dates, "open": o, "high": h, "low": l, "close": c, "atr": atr,
            "X": X, "names": names, "y": y, "features": f}
