"""Gold Wallet API — authenticated proxy to the local gold service.

The gold service (``backend/gold``, ``python -m gold.service``) runs as a
separate process on ``settings.GOLD_SERVICE_URL`` (default
http://127.0.0.1:18995). This router only forwards: it never invents a
price. When the service is unreachable it answers **503** with
``detail.code = "GOLD_SERVICE_UNAVAILABLE"``. Too many calls from one user:
**429** ``GOLD_RATE_LIMITED`` (``retry_after`` seconds). Errors coming from
the service keep their status and code (e.g. 400 ``UNKNOWN_CURRENCY``,
503 ``NO_PRICE``, 503 ``ANALYSIS_NOT_READY``) in
``{"success": false, "detail": {"code", "message_ar", "message_en"}}``.

Every success is ``{"success": true, "message": "OK", "data": <shape>}``.
Timestamps ``ts``/``generated_at``/``trained_at`` are epoch seconds;
history points are ``[epoch_ms, price_per_troy_oz]``.

GET /gold/price?currency=SAR                     (cache 3 s)
    {currency, fx_rate, fx_date, spot_usd_oz, bid_usd_oz, ask_usd_oz,
     price_oz, gram_24k_pure,
     karats: {"24K": per_gram, "22K", "21K", "18K", "14K", "12K", "10K", "9K"},
     purity: {"24K": 0.999, ...},
     status: "live"|"delayed"|"stale", age_s, ts, market: "open"|"closed",
     sources_used: [..], disputed: bool, rejected: {source: reason},
     indicative: null | {price_oz, karats, note, basis},   # PAXG-derived, only
                                                           # when spot not live
     cross_check: {proxy_adjusted_diff_pct?, daily_reference_diff_pct?, ...}}
    Show "live" only when status == "live". indicative is NOT a spot quote.

GET /gold/history?range=1d|1w|1m|6m|1y|5y|max&currency=SAR   (cache 60 s)
    {range, currency, interval: "5m"|"1h"|"1d"|"1mo/1d", unit: "per_troy_oz",
     gram_factor_24k, source, fx_mode, count, points: [[epoch_ms, price_oz], ...]}
    Per-gram of karat K = price_oz / 31.1034768 * purity[K].

GET /gold/analysis                                (cache 60 s)
    {available, generated_at, trained_at, price, price_basis,
     horizons: {"1d"|"1w"|"1m": {horizon, trading_days,
         direction: "up"|"down"|"none", abstain: bool,
         abstain_reasons: ["MODEL_NOT_SIGNIFICANT"|"WEAK_SIGNAL"|"DATA_STALE"|
                           "REGIME_UNUSUAL"|"NO_TRAINED_MODEL"],
         probability_up, confidence (null when abstaining),
         model: {name, significant, oos: {accuracy, baseline_accuracy, p_value,
                 brier, brier_baseline, log_loss, n, n_independent, from, to},
                 oos_hit_rate_at_this_edge: {min_edge, max_edge, n, hit_rate}}}},
     risk: {level: "low"|"medium"|"high", vol_annualized, ewma_vol_annualized,
            vol_percentile_3y, vol_ratio_1y, drawdown_1y},
     levels: {support: [{level, touches}], resistance: [{level, touches}]},
     indicators: {rsi14, macd_hist_pct, adx14, atr14, bollinger_pctb,
                  momentum_1m, momentum_3m, momentum_12m, dist_ma200,
                  liquidity_z, talib},
     macro: {real_yield_10y, real_yield_change_21d, usd_index_change_21d,
             breakeven_change_21d, cpi_yoy},
     news: {gold_price_volume_z?, gold_macro_tone_24h?, ...},
     reasons: [{code, ar, en, weight, data?}],          # top 5
     data: {last_daily_date, history_age_days, price_status, price_age_s,
            market, stale, history_rows},
     disclaimer: {ar, en}}

POST /gold/advice                                 (never cached, never logged)
    body: {"question": "buy"|"sell"|"now",
           "currency": "SAR",                        # optional
           "position": {"currency": "SAR",           # optional
                        "holdings": [{"karat": "21K", "grams": 20,
                                      "avg_cost": 300.0}]}}  # avg_cost per gram
    -> {action: "buy"|"sell"|"hold"|"wait"|"no_recommendation", question,
        direction: "up"|"down"|"none", confidence, risk, horizon,
        reason: {ar, en},          # <= 3 lines each, "\n"-separated
        abstain_reasons: [..],
        position: null | {market_value, cost?, unrealized_pl?, unrealized_pl_pct?},
        currency, price_status, disclaimer: {ar, en}}

GET /gold/making-charge?country=SA&karat=21K&grams=10&type=jewelry|coins|bars&currency=SAR
                                                  (cache 60 s)
    {estimate: true, country, country_rule, karat, type, grams, currency,
     gram_price, raw_gold_value,
     making_charge: {per_gram: {low, mid, high}, total: {low, mid, high},
                     method: "per_gram_usd"|"pct", pct_of_gold_value: {low, mid, high},
                     recoverable_on_resale: false},
     price_with_making: {low, mid, high},
     resale_value: {low, mid, high, buyback_discount_pct: [lo, mid, hi], basis},
     vat_rate: 0.15|0.05|null, vat_included: false,
     basis: "sourced"|"regional_default"|"unsourced_estimate"|"general_estimate",
     note, sources: [url], price_status, countries: [..]}

GET /gold/events?since=<epoch_s>&limit=50          (cache 15 s)
    {events: [{id, kind: "big_move_up"|"big_move_down"|"trend_change"|"risk_up"|
               "opportunity"|"economic_event", ts, severity: "low"|"medium"|"high",
               title: {ar, en}, data: {...}}], count, now}
    ids are stable: use them to de-duplicate notifications.

GET /gold/currencies                              (cache 10 min)
    {base: "USD", date, count, rates: {"SAR": 3.75, ...}, karats: ["24K", ...]}

GET /gold/health                                  (cache 5 s)
    {status: "ok"|"degraded", uptime_s, price: {status, age_s, market, ...},
     sources: [{source, kind: "spot"|"proxy", status, price, age_s, updates,
                rejected, errors, last_error, connected, reconnects, ...}],
     fx: {date, count}, history: {...}, engine: {trained_at, rows, scored_at, chosen}}
"""
from __future__ import annotations

import time
from collections import deque
from typing import Any
from uuid import UUID

import httpx
from fastapi import APIRouter, Body, Depends, HTTPException, Request

from ...core.config import settings
from ..deps import get_current_user_uuid
from ..responses import ok

router = APIRouter(prefix="/gold", tags=["Gold"])

CACHE_TTL = {"price": 3.0, "history": 60.0, "analysis": 60.0, "making-charge": 60.0,
             "events": 15.0, "currencies": 600.0, "health": 5.0}
ADVICE_PER_MIN = 20
_cache: dict[str, tuple[float, int, dict]] = {}
_calls: dict[str, deque] = {}
_transport: httpx.AsyncBaseTransport | None = None  # tests inject a fake service
_client: httpx.AsyncClient | None = None

MESSAGES = {
    "GOLD_SERVICE_UNAVAILABLE": ("خدمة أسعار الذهب غير متاحة حالياً", "Gold price service is unavailable"),
    "GOLD_RATE_LIMITED": ("طلبات كثيرة، حاول بعد قليل", "Too many requests, try again shortly"),
}


def _client_get() -> httpx.AsyncClient:
    global _client
    if _client is None or _client.is_closed:
        _client = httpx.AsyncClient(base_url=settings.GOLD_SERVICE_URL.rstrip("/"),
                                    timeout=settings.GOLD_SERVICE_TIMEOUT_S, transport=_transport)
    return _client


def set_transport(transport: httpx.AsyncBaseTransport | None) -> None:
    """Testing hook: route calls to a fake service."""
    global _transport, _client
    _transport, _client = transport, None
    _cache.clear()
    _calls.clear()


def _fail(status: int, code: str, message_en: str | None = None, retry_after: int | None = None):
    ar, en = MESSAGES.get(code, (message_en or code, message_en or code))
    detail: dict[str, Any] = {"code": code, "message_ar": ar, "message_en": message_en or en}
    if retry_after is not None:
        detail["retry_after"] = retry_after
    raise HTTPException(status_code=status, detail=detail)


def _rate_limit(user_id: UUID, bucket: str, per_min: int) -> None:
    now = time.monotonic()
    q = _calls.setdefault(f"{user_id}:{bucket}", deque())
    while q and now - q[0] > 60:
        q.popleft()
    if len(q) >= per_min:
        _fail(429, "GOLD_RATE_LIMITED", retry_after=max(1, int(60 - (now - q[0])) + 1))
    q.append(now)
    if len(_calls) > 50_000:  # bound memory
        for k in [k for k, v in _calls.items() if not v or now - v[-1] > 60]:
            _calls.pop(k, None)


async def _forward(method: str, path: str, params: dict | None = None, json: dict | None = None):
    try:
        r = await _client_get().request(method, path, params=params, json=json)
    except (httpx.HTTPError, OSError):
        _fail(503, "GOLD_SERVICE_UNAVAILABLE")
    try:
        body = r.json()
    except ValueError:
        _fail(503, "GOLD_SERVICE_UNAVAILABLE")
    if r.status_code == 200 and body.get("ok"):
        return r.status_code, body["data"]
    err = body.get("error") or {}
    if r.status_code >= 500 and r.status_code != 503:
        _fail(503, "GOLD_SERVICE_UNAVAILABLE")
    _fail(r.status_code, str(err.get("code") or "GOLD_ERROR"), str(err.get("message") or ""))


async def _cached_get(kind: str, params: dict):
    clean = {k: v for k, v in params.items() if v is not None}
    key = kind + "?" + "&".join(f"{k}={clean[k]}" for k in sorted(clean))
    hit = _cache.get(key)
    now = time.monotonic()
    if hit and now - hit[0] < CACHE_TTL[kind]:
        return ok(hit[2])
    _, data = await _forward("GET", f"/v1/{kind}", params=clean)
    _cache[key] = (now, 200, data)
    if len(_cache) > 2000:
        for k in [k for k, v in _cache.items() if now - v[0] > 600]:
            _cache.pop(k, None)
    return ok(data)


def _limit(user_id: UUID):
    _rate_limit(user_id, "all", settings.GOLD_RATE_LIMIT_PER_MIN)


def _cur(currency: str | None) -> str | None:
    if currency is None:
        return None
    c = currency.strip().upper()
    if not (len(c) == 3 and c.isalpha()):
        _fail(400, "UNKNOWN_CURRENCY", "currency must be a 3-letter code")
    return c


@router.get("/price", summary="Live gold price (spot consensus) in a currency, per karat")
async def gold_price(currency: str = "USD", user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("price", {"currency": _cur(currency)})


@router.get("/history", summary="Gold price history")
async def gold_history(range: str = "1m", currency: str = "USD",  # noqa: A002
                       user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("history", {"range": range[:4], "currency": _cur(currency)})


@router.get("/analysis", summary="Engine analysis (direction / risk / levels / reasons)")
async def gold_analysis(user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("analysis", {})


@router.post("/advice", summary="Answer to buy? / sell? / what now? (stateless)")
async def gold_advice(request: Request, payload: dict = Body(...),
                      user_id: UUID = Depends(get_current_user_uuid)):
    # The position in the body is forwarded once and never stored or logged.
    _limit(user_id)
    _rate_limit(user_id, "advice", ADVICE_PER_MIN)
    if int(request.headers.get("content-length") or 0) > 16_384:
        _fail(413, "GOLD_BODY_TOO_LARGE", "request body too large")
    _, data = await _forward("POST", "/v1/advice", json=payload)
    return ok(data)


@router.get("/making-charge", summary="Making-charge (المصنعية) estimate")
async def gold_making_charge(country: str = "default", karat: str = "21K", grams: float = 1.0,
                             type: str = "jewelry", currency: str = "USD",  # noqa: A002
                             user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("making-charge", {"country": country[:8], "karat": karat[:4],
                                               "grams": grams, "type": type[:8],
                                               "currency": _cur(currency)})


@router.get("/events", summary="Recent market events for alerts")
async def gold_events(since: float = 0, limit: int = 50, user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("events", {"since": int(since), "limit": max(1, min(200, limit))})


@router.get("/currencies", summary="Supported currencies and USD rates")
async def gold_currencies(user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("currencies", {})


@router.get("/health", summary="Gold service health and per-source status")
async def gold_health(user_id: UUID = Depends(get_current_user_uuid)):
    _limit(user_id)
    return await _cached_get("health", {})
