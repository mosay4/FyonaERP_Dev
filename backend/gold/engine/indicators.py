"""Technical indicators (numpy). TA-Lib is used when it is importable (its
wheels bundle the C library); the numpy versions below are equivalent
Wilder/EMA implementations and are what the tests compare against."""
from __future__ import annotations

import numpy as np

try:  # pragma: no cover - availability depends on the venv
    import talib  # type: ignore
except Exception:  # noqa: BLE001
    talib = None

USE_TALIB = talib is not None


def ema(x: np.ndarray, n: int) -> np.ndarray:
    out = np.full_like(x, np.nan, dtype=float)
    a = 2.0 / (n + 1)
    if len(x) < n:
        return out
    out[n - 1] = np.mean(x[:n])
    for i in range(n, len(x)):
        out[i] = a * x[i] + (1 - a) * out[i - 1]
    return out


def wilder(x: np.ndarray, n: int, start: int = 0) -> np.ndarray:
    """Wilder smoothing seeded with the simple mean of the first n values."""
    out = np.full(len(x), np.nan)
    if len(x) < start + n:
        return out
    out[start + n - 1] = np.mean(x[start:start + n])
    for i in range(start + n, len(x)):
        out[i] = (out[i - 1] * (n - 1) + x[i]) / n
    return out


def rsi_np(c: np.ndarray, n: int = 14) -> np.ndarray:
    d = np.diff(c, prepend=np.nan)
    up, dn = np.where(d > 0, d, 0.0), np.where(d < 0, -d, 0.0)
    au, ad = wilder(up, n, 1), wilder(dn, n, 1)
    with np.errstate(divide="ignore", invalid="ignore"):
        rs = au / ad
        out = 100 - 100 / (1 + rs)
    out[(ad == 0) & ~np.isnan(au)] = 100.0
    return out


def macd_np(c: np.ndarray, fast=12, slow=26, signal=9):
    m = ema(c, fast) - ema(c, slow)
    sig = np.full_like(m, np.nan)
    valid = ~np.isnan(m)
    if valid.sum() >= signal:
        idx = np.argmax(valid)
        sig[idx:] = ema(m[idx:], signal)
    return m, sig, m - sig


def true_range(h, l, c):
    pc = np.roll(c, 1)
    pc[0] = np.nan
    tr = np.nanmax(np.vstack([h - l, np.abs(h - pc), np.abs(l - pc)]), axis=0)
    tr[0] = h[0] - l[0]
    return tr


def atr_np(h, l, c, n=14):
    return wilder(true_range(h, l, c), n, 1)


def adx_np(h, l, c, n=14):
    up = np.diff(h, prepend=np.nan)
    dn = -np.diff(l, prepend=np.nan)
    pdm = np.where((up > dn) & (up > 0), up, 0.0)
    ndm = np.where((dn > up) & (dn > 0), dn, 0.0)
    tr = true_range(h, l, c)
    # Wilder sums (TA-Lib convention)
    def wsum(x):
        out = np.full(len(x), np.nan)
        if len(x) <= n:
            return out
        out[n] = np.sum(x[1:n + 1])
        for i in range(n + 1, len(x)):
            out[i] = out[i - 1] - out[i - 1] / n + x[i]
        return out
    atr_s, p_s, n_s = wsum(tr), wsum(pdm), wsum(ndm)
    with np.errstate(divide="ignore", invalid="ignore"):
        pdi, ndi = 100 * p_s / atr_s, 100 * n_s / atr_s
        dx = 100 * np.abs(pdi - ndi) / (pdi + ndi)
    adx = np.full(len(c), np.nan)
    first = 2 * n - 1
    if len(c) > first:
        adx[first] = np.nanmean(dx[n:first + 1])
        for i in range(first + 1, len(c)):
            adx[i] = (adx[i - 1] * (n - 1) + dx[i]) / n
    return adx, pdi, ndi


def bollinger_np(c, n=20, k=2.0):
    mid = np.full_like(c, np.nan, dtype=float)
    sd = np.full_like(c, np.nan, dtype=float)
    for i in range(n - 1, len(c)):
        w = c[i - n + 1:i + 1]
        mid[i], sd[i] = w.mean(), w.std()
    return mid + k * sd, mid, mid - k * sd


def rsi(c, n=14):
    return talib.RSI(c, n) if USE_TALIB else rsi_np(c, n)


def macd(c):
    return talib.MACD(c, 12, 26, 9) if USE_TALIB else macd_np(c)


def atr(h, l, c, n=14):
    return talib.ATR(h, l, c, n) if USE_TALIB else atr_np(h, l, c, n)


def adx(h, l, c, n=14):
    if USE_TALIB:
        return talib.ADX(h, l, c, n), talib.PLUS_DI(h, l, c, n), talib.MINUS_DI(h, l, c, n)
    return adx_np(h, l, c, n)


def bollinger(c, n=20, k=2.0):
    return talib.BBANDS(c, n, k, k, 0) if USE_TALIB else bollinger_np(c, n, k)


# -- volatility / risk --------------------------------------------------------

def log_returns(c: np.ndarray) -> np.ndarray:
    r = np.diff(np.log(c), prepend=np.nan)
    return r


def rolling_std(x: np.ndarray, n: int) -> np.ndarray:
    out = np.full(len(x), np.nan)
    for i in range(n, len(x)):
        out[i] = np.nanstd(x[i - n + 1:i + 1], ddof=1)
    return out


def ewma_vol(r: np.ndarray, lam: float = 0.94) -> np.ndarray:
    """RiskMetrics EWMA daily volatility (a GARCH(1,1) special case)."""
    out = np.full(len(r), np.nan)
    v = None
    for i, x in enumerate(r):
        if np.isnan(x):
            continue
        v = x * x if v is None else lam * v + (1 - lam) * x * x
        out[i] = np.sqrt(v)
    return out


def drawdown(c: np.ndarray, n: int = 252) -> np.ndarray:
    out = np.full(len(c), np.nan)
    for i in range(len(c)):
        peak = np.max(c[max(0, i - n + 1):i + 1])
        out[i] = c[i] / peak - 1
    return out


def rolling_mean(x: np.ndarray, n: int) -> np.ndarray:
    out = np.full(len(x), np.nan)
    cs = np.nancumsum(np.nan_to_num(x))
    for i in range(n - 1, len(x)):
        out[i] = (cs[i] - (cs[i - n] if i >= n else 0)) / n
    return out


# -- support / resistance ----------------------------------------------------

def pivots(h: np.ndarray, l: np.ndarray, w: int = 5) -> tuple[list[float], list[float]]:
    highs, lows = [], []
    for i in range(w, len(h) - w):
        if h[i] == np.max(h[i - w:i + w + 1]):
            highs.append(float(h[i]))
        if l[i] == np.min(l[i - w:i + w + 1]):
            lows.append(float(l[i]))
    return highs, lows


def cluster_levels(levels: list[float], tol: float) -> list[dict]:
    """Greedy 1-D clustering: consecutive sorted pivots within ``tol`` merge;
    a level's strength is the number of pivots (touches) in it."""
    out: list[dict] = []
    for p in sorted(levels):
        if out and p - out[-1]["_last"] <= tol:
            c = out[-1]
            c["_pts"].append(p)
            c["_last"] = p
        else:
            out.append({"_pts": [p], "_last": p})
    return [{"level": float(np.mean(c["_pts"])), "touches": len(c["_pts"])} for c in out]


def support_resistance(h, l, c, atr_now: float, lookback: int = 250, n: int = 3) -> dict:
    h, l = h[-lookback:], l[-lookback:]
    price = float(c[-1])
    hi, lo = pivots(h, l)
    levels = cluster_levels(hi + lo, max(atr_now * 0.5, price * 0.002))
    sup = sorted([x for x in levels if x["level"] < price], key=lambda x: -x["level"])[:n]
    res = sorted([x for x in levels if x["level"] > price], key=lambda x: x["level"])[:n]
    return {"support": [{"level": round(x["level"], 2), "touches": x["touches"]} for x in sup],
            "resistance": [{"level": round(x["level"], 2), "touches": x["touches"]} for x in res]}
