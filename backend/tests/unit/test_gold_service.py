"""Gold service: karat/FX math, live aggregation (outliers, failover,
staleness), making charges, advice abstention, events, local HTTP API.

Pure-python parts only (no numpy); runs in the FYONA venv and in
/opt/fyona-gold/venv (``pytest --noconftest``). No network."""
import asyncio
import json
from datetime import datetime, timezone

import pytest

from gold import advice as adv
from gold import events as ev
from gold import making_charges as mc
from gold.aggregator import Aggregator, spot_market_open
from gold.api import GoldApp
from gold.karats import PURITY, TROY_OUNCE_GRAMS, gram_price, karat_table, normalize_karat
from gold.store import Store

WED = datetime(2026, 12, 2, 15, 0, tzinfo=timezone.utc).timestamp()  # market open
SAT = datetime(2026, 12, 5, 15, 0, tzinfo=timezone.utc).timestamp()  # market closed


class Clock:
    def __init__(self, t):
        self.t = t

    def __call__(self):
        return self.t


def make_agg(t=WED, spot=("a", "b", "c"), proxy=("p",)):
    clk = Clock(t)
    return Aggregator(list(spot), list(proxy), clock=clk), clk


# -- karats / fx -----------------------------------------------------------------

def test_karat_math_and_fx():
    spot = TROY_OUNCE_GRAMS * 100  # 100 USD per pure gram
    assert gram_price(spot, "24K") == pytest.approx(99.9)
    assert gram_price(spot, "21K", fx=3.75) == pytest.approx(100 * 0.875 * 3.75)
    t = karat_table(spot)
    assert list(t) == ["24K", "22K", "21K", "18K", "14K", "12K", "10K", "9K"]
    assert t["18K"] == pytest.approx(75.0) and t["9K"] == pytest.approx(37.5)
    assert PURITY["22K"] == 0.916 and PURITY["14K"] == 0.585
    assert normalize_karat(21) == normalize_karat("21k") == "21K"
    with pytest.raises(ValueError):
        normalize_karat("23K")


# -- aggregator ------------------------------------------------------------------

def test_consensus_is_median_of_fresh_spot_and_live():
    a, clk = make_agg()
    a.update("a", 4000.0, WED - 1)
    a.update("b", 4002.0, WED - 2)
    a.update("c", 4001.0, WED - 1)
    s = a.snapshot()
    assert s["price"] == 4001.0 and s["status"] == "live" and s["market"] == "open"
    assert s["sources_used"] == ["a", "b", "c"] and not s["rejected"]


def test_outlier_rejected_by_robust_z_and_band():
    a, clk = make_agg()
    a.update("a", 4000.0, WED)
    a.update("b", 4001.0, WED)
    a.update("c", 4100.0, WED)  # +2.5 %
    s = a.snapshot()
    assert "c" in s["rejected"] and s["price"] == pytest.approx(4000.5)
    assert all(h["source"] != "c" or h["last_reject_reason"] for h in a.health())


def test_two_sources_disagree_proxy_breaks_tie_and_no_proxy_flags_dispute():
    a, clk = make_agg(spot=("a", "b"))
    # learn a basis while both agree: spot 4000, PAXG 3960 -> basis ~1.0101
    a.update("a", 4000.0, WED)
    a.update("b", 4000.0, WED)
    a.update("p", 3960.0)
    clk.t += 5
    a.update("a", 4000.0, clk.t)
    a.update("b", 4100.0, clk.t)  # b goes wrong
    a.update("p", 3960.0)
    s = a.snapshot()
    assert s["price"] == 4000.0 and "b" in s["rejected"]
    b, _ = make_agg(spot=("a", "b"), proxy=())
    b.update("a", 4000.0, WED)
    b.update("b", 4100.0, WED)
    s = b.snapshot()
    assert s["disputed"] is True


def test_sanity_rejections():
    a, _ = make_agg()
    assert not a.update("a", float("nan"))
    assert not a.update("a", 5.0)
    assert not a.update("a", 4000.0, WED + 3600)  # future timestamp
    assert not a.update("a", None, None, 4001.0, 4000.0)  # crossed
    assert a.sources["a"].rejected == 4


def test_failover_and_staleness_never_reports_old_price_as_live():
    a, clk = make_agg(spot=("a", "b"))
    a.update("a", 4000.0, WED)
    a.update("b", 4004.0, WED)
    assert a.snapshot()["status"] == "live"
    # source b stops; a keeps updating -> consensus from a alone, still live
    for i in range(1, 40):
        clk.t = WED + i * 30
        a.update("a", 4000.0 + i, clk.t)
    s = a.snapshot()
    assert s["sources_used"] == ["a"] and s["status"] == "live" and s["price"] == 4039.0
    # a stops too
    clk.t += 60
    s = a.snapshot()
    assert s["status"] == "delayed" and s["price"] == 4039.0
    clk.t += 16 * 60
    s = a.snapshot()
    assert s["status"] == "stale" and s["price"] == 4039.0 and s["sources_used"] == []


def test_repeated_value_ages_from_first_sighting():
    a, clk = make_agg(spot=("a",), proxy=())
    a.update("a", 4000.0, WED)
    for i in range(1, 5):
        clk.t = WED + i * 20
        a.update("a", 4000.0, clk.t)  # same price, fresh timestamps (re-stamping feed)
    assert a.snapshot()["status"] == "delayed"


def test_market_closed_caps_age_and_proxies_are_only_indicative():
    assert spot_market_open(WED) and not spot_market_open(SAT)
    a, clk = make_agg(t=SAT, spot=("a",), proxy=("p",))
    a.update("a", 4000.0, SAT)  # a feed re-stamping Friday's close
    a.update("p", 3960.0)
    s = a.snapshot()
    assert s["status"] == "stale" and s["market"] == "closed"
    # no basis learned (spot never live): proxy is not turned into a price
    assert s["indicative"] is None and s["price"] == 4000.0
    a.seed_basis(4000.0 / 3960.0, SAT - 3600)
    s = a.snapshot()
    assert s["indicative"]["price"] == pytest.approx(4000.0) and "not a spot" in s["indicative"]["note"]
    assert s["price"] == 4000.0 and s["status"] == "stale"


def test_only_proxy_never_becomes_price():
    a, _ = make_agg(spot=("a",), proxy=("p",))
    a.update("p", 3960.0)
    s = a.snapshot()
    assert s["price"] is None and s["status"] == "stale"


def test_ws_reconnect_counted_in_health():
    a, _ = make_agg()
    a.set_connected("p", True)
    a.set_connected("p", False)
    a.error("p", "ConnectionClosed")
    a.set_connected("p", True)
    h = {x["source"]: x for x in a.health()}
    assert h["p"]["reconnects"] == 1 and h["p"]["errors"] == 1


# -- making charges ------------------------------------------------------------------

SPOT = TROY_OUNCE_GRAMS * 100


def test_making_charge_sa_uses_regional_per_gram_range():
    r = mc.estimate("SA", "21K", 10, "jewelry", SPOT, 3.75, "SAR")
    assert r["estimate"] is True and r["basis"] == "regional_default"
    assert r["making_charge"]["per_gram"]["low"] == pytest.approx(3 / 3.6725 * 3.75, abs=0.01)
    assert r["making_charge"]["per_gram"]["high"] == pytest.approx(30 / 3.6725 * 3.75, abs=0.01)
    assert r["raw_gold_value"] == pytest.approx(10 * 100 * 0.875 * 3.75)
    assert r["making_charge"]["recoverable_on_resale"] is False
    assert r["resale_value"]["high"] < r["raw_gold_value"] < r["price_with_making"]["low"]
    assert r["vat_rate"] == 0.15 and r["sources"]


def test_making_charge_pct_default_and_types():
    r = mc.estimate("IN", "22K", 5, "jewelry", SPOT, 1.0, "USD")
    assert r["basis"] == "sourced" and r["making_charge"]["method"] == "pct"
    assert r["making_charge"]["per_gram"]["mid"] == pytest.approx(91.6 * 0.12, abs=0.01)
    d = mc.estimate("ZZ", "18K", 1, "jewelry", SPOT, 1.0, "USD")
    assert d["country_rule"] == "default" and d["basis"] == "regional_default"
    bar = mc.estimate("AE", "24K", 100, "bars", SPOT, 1.0, "USD")
    assert bar["making_charge"]["pct_of_gold_value"]["high"] <= 3
    for c in ("SA", "AE", "KW", "QA", "BH", "OM", "YE", "EG", "JO", "IQ", "SY", "MA", "TR", "US", "GB", "IN"):
        assert c in mc.COUNTRIES
    with pytest.raises(ValueError):
        mc.estimate("SA", "21K", 1, "rings", SPOT, 1.0, "USD")
    with pytest.raises(ValueError):
        mc.estimate("SA", "21K", -1, "jewelry", SPOT, 1.0, "USD")


# -- advice ------------------------------------------------------------------------

def _analysis(d1w="none", risk="medium", abstain=True, codes=("MODEL_NOT_SIGNIFICANT",)):
    hz = {}
    for h in ("1d", "1w", "1m"):
        if h == "1w" and not abstain:
            hz[h] = {"horizon": h, "direction": d1w, "abstain": False, "abstain_reasons": [],
                     "confidence": 0.61, "model": {"oos": {"accuracy": 0.58, "baseline_accuracy": 0.52}}}
        else:
            hz[h] = {"horizon": h, "direction": "none", "abstain": True, "abstain_reasons": list(codes),
                     "confidence": None}
    return {"available": True, "horizons": hz, "risk": {"level": risk},
            "reasons": [{"code": "TREND_UP", "ar": "صاعد", "en": "up"}], "disclaimer": {"ar": "x", "en": "x"}}


def test_advice_abstains_when_engine_abstains():
    for q in ("buy", "sell", "now"):
        r = adv.advise(q, _analysis())
        assert r["action"] == "no_recommendation" and r["direction"] == "none" and r["confidence"] is None
        assert "MODEL_NOT_SIGNIFICANT" in r["abstain_reasons"]
    r = adv.advise("buy", _analysis(codes=("DATA_STALE",)))
    assert "not current" in r["reason"]["en"]
    assert adv.advise("buy", {})["action"] == "no_recommendation"


def test_advice_actions_follow_signal_and_position():
    up = _analysis("up", abstain=False)
    assert adv.advise("buy", up)["action"] == "buy"
    assert adv.advise("buy", _analysis("up", risk="high", abstain=False))["action"] == "wait"
    assert adv.advise("sell", up)["action"] == "hold"
    down = _analysis("down", abstain=False)
    pos = {"holdings": [{"karat": "21K", "grams": 10, "avg_cost": 50}]}
    r = adv.advise("sell", down, SPOT, 1.0, pos)
    assert r["action"] == "sell" and r["position"]["market_value"] == pytest.approx(875.0)
    assert r["position"]["unrealized_pl"] == pytest.approx(375.0)
    assert adv.advise("sell", down)["action"] == "wait"
    assert adv.advise("buy", down)["action"] == "wait"
    lines = r["reason"]["en"].split("\n")
    assert 1 <= len(lines) <= 3 and len(r["reason"]["ar"].split("\n")) <= 3


# -- events ------------------------------------------------------------------------

def test_events_big_move_dedupe_and_cooldown(tmp_path):
    st = Store(tmp_path / "g.sqlite3")
    live = {"status": "live", "price": 4100.0}
    c1 = ev.detect(None, None, live, prev_close=4000.0, daily_vol=0.01, now=WED)
    assert [e["kind"] for e in c1] == ["big_move_up"] and c1[0]["id"] == "big_move_up:2026-12-02"
    assert len(ev.emit(st, c1, now=WED)) == 1
    assert ev.emit(st, ev.detect(None, None, live, 4000.0, 0.01, now=WED + 60), now=WED + 60) == []
    # small move: nothing
    assert ev.detect(None, None, {"status": "live", "price": 4010.0}, 4000.0, 0.01, now=WED) == []
    # stale price: never an event
    assert ev.detect(None, None, {"status": "stale", "price": 4300.0}, 4000.0, 0.01, now=WED) == []
    assert st.events(0)[0]["id"] == "big_move_up:2026-12-02"


def test_events_trend_change_risk_up_opportunity():
    prev = {"available": True, "horizons": {"1w": {"direction": "down"}}, "risk": {"level": "low"}}
    cur = {"available": True, "horizons": {"1w": {"direction": "up", "confidence": 0.6}},
           "risk": {"level": "high", "vol_annualized": 0.3}}
    kinds = sorted(e["kind"] for e in ev.detect(prev, cur, None, None, None, now=WED))
    assert kinds == ["opportunity", "risk_up", "trend_change"]
    news = {"gold_price_volume_z": 4.2}
    out = ev.detect(None, None, None, None, None, news=news, macro_new=["CPIAUCSL"], now=WED)
    assert {e["id"] for e in out} == {"economic_event:news:gold_price:2026-12-02",
                                      "economic_event:macro:CPIAUCSL:2026-12-02"}


# -- local HTTP API ----------------------------------------------------------------

def _app(tmp_path, analysis=None):
    a, clk = make_agg(spot=("a", "b"))
    a.update("a", 4000.0, WED)
    a.update("b", 4001.0, WED)
    st = Store(tmp_path / "g.sqlite3")
    state = {"fx": {"date": "2026-12-02", "rates": {"SAR": 3.75, "EGP": 50.0, "BTC": 0.00001}},
             "analysis": analysis, "started": WED}
    return GoldApp(st, a, state)


def _call(app, method, target, body=b""):
    return asyncio.run(app.handle(method, target, body))


def test_local_api_endpoints(tmp_path):
    app = _app(tmp_path, _analysis())
    st, r = _call(app, "GET", "/v1/price?currency=SAR")
    assert st == 200 and r["ok"]
    d = r["data"]
    assert d["status"] == "live" and d["currency"] == "SAR"
    assert d["karats"]["21K"] == pytest.approx(4000.5 / TROY_OUNCE_GRAMS * 0.875 * 3.75, abs=1e-3)
    st, r = _call(app, "GET", "/v1/price?currency=BTC")
    assert st == 400 and r["error"]["code"] == "UNKNOWN_CURRENCY"
    st, r = _call(app, "GET", "/v1/history?range=2y")
    assert st == 400 and r["error"]["code"] == "BAD_RANGE"
    st, r = _call(app, "GET", "/v1/history?range=1y&currency=SAR")
    assert st == 200 and r["data"]["points"] == []
    st, r = _call(app, "GET", "/v1/making-charge?country=EG&karat=21&grams=2&currency=EGP")
    assert st == 200 and r["data"]["estimate"] is True
    body = json.dumps({"question": "buy", "position": {"currency": "SAR",
                       "holdings": [{"karat": "21K", "grams": 5, "avg_cost": 400}]}}).encode()
    st, r = _call(app, "POST", "/v1/advice", body)
    assert st == 200 and r["data"]["action"] == "no_recommendation" and r["data"]["currency"] == "SAR"
    assert r["data"]["position"]["market_value"] > 0
    st, r = _call(app, "POST", "/v1/advice", b"{bad")
    assert st == 400
    st, r = _call(app, "GET", "/v1/currencies")
    assert set(r["data"]["rates"]) == {"SAR", "EGP"}  # crypto tokens filtered
    st, r = _call(app, "GET", "/v1/events?since=0")
    assert st == 200 and r["data"]["events"] == []
    st, r = _call(app, "GET", "/v1/health")
    assert st == 200 and {s["source"] for s in r["data"]["sources"]} == {"a", "b", "p"}
    assert _call(app, "GET", "/v1/nope")[0] == 404


def test_local_api_analysis_not_ready_and_no_price(tmp_path):
    app = _app(tmp_path, None)
    st, r = _call(app, "GET", "/v1/analysis")
    assert st == 503 and r["error"]["code"] == "ANALYSIS_NOT_READY"
    a, _ = make_agg()
    app2 = GoldApp(Store(tmp_path / "h.sqlite3"), a, {"fx": {}})
    st, r = _call(app2, "GET", "/v1/price")
    assert st == 503 and r["error"]["code"] == "NO_PRICE"
