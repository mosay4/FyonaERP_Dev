"""Gold engine: indicators, no look-ahead features, walk-forward on a small
recorded fixture (real Binance PAXG daily candles + FRED series), honest
significance / abstention. Needs the gold venv (numpy, scipy, statsmodels,
xgboost); skipped elsewhere. No network."""
import csv
import math
import time
from pathlib import Path

import pytest

np = pytest.importorskip("numpy")
pytest.importorskip("scipy")
pytest.importorskip("statsmodels")
pytest.importorskip("xgboost")

from gold.engine import analysis as A  # noqa: E402
from gold.engine import features as F  # noqa: E402
from gold.engine import indicators as ind  # noqa: E402
from gold.engine.walkforward import evaluate, metrics, significant  # noqa: E402

FIX = Path(__file__).resolve().parents[2] / "gold" / "engine" / "fixtures"


def load_fixture():
    rows = []
    with open(FIX / "paxg_daily_2021_2025.csv") as fh:
        for r in csv.DictReader(line for line in fh if not line.startswith("#")):
            rows.append({"date": r["date"], "open": float(r["open"]), "high": float(r["high"]),
                         "low": float(r["low"]), "close": float(r["close"]),
                         "volume_usd": float(r["volume_usd"]), "basis": 1.0})
    macro: dict = {}
    with open(FIX / "fred_2021_2025.csv") as fh:
        for r in csv.DictReader(line for line in fh if not line.startswith("#")):
            macro.setdefault(r["series"], []).append((r["date"], float(r["value"])))
    return rows, macro


def synthetic(n=900, drift=0.0, seed=1, ar=0.0):
    rng = np.random.default_rng(seed)
    r = np.zeros(n)
    e = rng.normal(0, 0.01, n)
    for i in range(1, n):
        r[i] = drift + ar * r[i - 1] + e[i]
    c = 1800 * np.exp(np.cumsum(r))
    import datetime as dt
    d0 = dt.date(2020, 1, 1)
    days, d = [], d0
    while len(days) < n:
        if d.weekday() < 5:
            days.append(d.isoformat())
        d += dt.timedelta(days=1)
    return [{"date": days[i], "open": c[i - 1] if i else c[0], "high": c[i] * 1.004, "low": c[i] * 0.996,
             "close": c[i], "volume_usd": 1e6, "basis": 1.0} for i in range(n)]


def test_numpy_indicators_match_talib_when_available():
    rows, _ = load_fixture()
    c = np.array([r["close"] for r in rows])
    h = np.array([r["high"] for r in rows])
    lo = np.array([r["low"] for r in rows])
    r_np = ind.rsi_np(c)
    assert np.nanmin(r_np) >= 0 and np.nanmax(r_np) <= 100
    if ind.talib is None:
        pytest.skip("TA-Lib not installed")
    t = ind.talib
    for a, b in ((r_np, t.RSI(c, 14)), (ind.atr_np(h, lo, c), t.ATR(h, lo, c, 14)),
                 (ind.macd_np(c)[0], t.MACD(c)[0]), (ind.adx_np(h, lo, c)[0], t.ADX(h, lo, c, 14))):
        m = ~np.isnan(a) & ~np.isnan(b)
        assert m.sum() > 500
        # seeding differs slightly (EMA start); values converge
        assert np.allclose(a[m][200:], b[m][200:], rtol=1e-4, atol=1e-3)


def test_support_resistance_levels_bracket_price():
    rows, _ = load_fixture()
    c = np.array([r["close"] for r in rows])
    h = np.array([r["high"] for r in rows])
    lo = np.array([r["low"] for r in rows])
    sr = ind.support_resistance(h, lo, c, atr_now=float(ind.atr_np(h, lo, c)[-1]))
    assert all(x["level"] < c[-1] for x in sr["support"])
    assert all(x["level"] > c[-1] for x in sr["resistance"])


def test_features_have_no_look_ahead():
    rows, macro = load_fixture()
    full = F.build(rows, macro)
    cut = 700
    part = F.build(rows[:cut], macro)
    a, b = full["X"][:cut - 1], part["X"][:cut - 1]
    assert np.array_equal(np.isnan(a), np.isnan(b))
    m = ~np.isnan(a)
    assert np.allclose(a[m], b[m], rtol=1e-9, atol=1e-12)
    # labels are the only thing that looks forward, and only by h days
    assert np.isnan(full["y"]["1w"][-5:]).all() and not np.isnan(full["y"]["1w"][-6])


def test_walk_forward_on_recorded_fixture_reports_real_metrics():
    rows, macro = load_fixture()
    t0 = time.time()
    tr = A.train(rows, macro, min_train=400, step=42)
    assert time.time() - t0 < 600
    rep = A.report(tr)
    for hk in ("1d", "1w", "1m"):
        h = rep["horizons"][hk]
        assert h["chosen"] in {"baseline_majority", "logistic_regression", "xgboost",
                               "trend_following", "mean_reversion"}
        ev = h["models"][h["chosen"]]["evaluation"]
        assert 0 <= ev["accuracy"] <= 1 and 0 <= ev["p_value"] <= 1
        assert 0 <= ev["brier"] <= 1 and ev["n_independent"] <= ev["n"]
        sel = h["models"][h["chosen"]]["selection"]
        assert sel["to"] < ev["from"]  # selection strictly before evaluation
        assert isinstance(h["significant"], bool)
        # honest: no single-asset daily direction model is anywhere near 99 %
        assert ev["accuracy"] < 0.8
    out = A.score(tr, rows, macro, {"status": "stale", "market": "closed"}, now=time.time())
    for hz in out["horizons"].values():
        assert hz["abstain"] and "DATA_STALE" in hz["abstain_reasons"]  # fixture ends 2025
        assert hz["direction"] == "none" and hz["confidence"] is None
    assert out["risk"]["level"] in ("low", "medium", "high")


def test_random_walk_is_not_significant_and_engine_abstains():
    rows = synthetic(900, seed=3)
    tr = A.train(rows, {}, min_train=300, step=42)
    for hk, h in tr["horizons"].items():
        assert not h["significant"], hk
    last = rows[-1]["date"]
    now = time.mktime(time.strptime(last, "%Y-%m-%d")) + 3600 * 12
    out = A.score(tr, rows, {}, {"status": "live", "market": "open", "price": None}, now=now)
    for hz in out["horizons"].values():
        assert hz["abstain"] and "MODEL_NOT_SIGNIFICANT" in hz["abstain_reasons"]


def test_pipeline_detects_a_real_signal():
    # strongly autocorrelated returns: momentum must be found and pass the test
    rows = synthetic(900, seed=5, ar=0.6)
    tr = A.train(rows, {}, min_train=300, step=42)
    ev = tr["horizons"]["1d"]["evaluation"]
    e = ev["models"][ev["chosen"]]["evaluation"]
    assert e["accuracy"] > e["baseline_accuracy"] + 0.1
    assert significant(ev) and tr["horizons"]["1d"]["significant"]


def test_metrics_binomial_uses_independent_samples():
    y = np.array([1.0, 0.0] * 200)
    p = np.where(y == 1, 0.7, 0.3)
    base = np.ones_like(y)
    m = metrics(p, y, base, h=5, base_p=np.full_like(y, 0.5))
    assert m["accuracy"] == 1.0 and m["n_independent"] == math.ceil(400 / 5)
    assert m["p_value"] < 1e-6 and m["brier"] == pytest.approx(0.09)


def test_evaluate_needs_history():
    rows = synthetic(200)
    Fm = F.build(rows, {})
    out = evaluate(Fm["X"], Fm["y"]["1d"], Fm["names"], Fm["dates"], 1, min_train=150)
    assert out.get("error") == "not_enough_history"
