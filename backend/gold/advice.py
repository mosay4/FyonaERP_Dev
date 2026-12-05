"""Answers to the app's three quick questions (buy? / sell? / what now?).

Stateless: the optional position (grams per karat, average cost, currency)
is used only to compute this one answer. It is never stored or logged.

Logic (built only from the engine output):

* Horizon preference: 1w, then 1m, then 1d - the first horizon whose model
  does NOT abstain drives the answer.
* All horizons abstain -> ``no_recommendation`` (with the abstention reason).
* Signal up:   buy?  -> ``buy`` (``wait`` if risk is high)
               sell? -> ``hold``
               now?  -> ``buy`` without a position, ``hold`` with one
* Signal down: buy?  -> ``wait``
               sell? -> ``sell`` (only with a position, else ``wait``)
               now?  -> ``sell`` with a position, else ``wait``
"""
from __future__ import annotations

from .karats import gram_price, normalize_karat

ORDER = ("1w", "1m", "1d")
QUESTIONS = ("buy", "sell", "now")
H_AR = {"1d": "يوم", "1w": "أسبوع", "1m": "شهر"}
H_EN = {"1d": "1 day", "1w": "1 week", "1m": "1 month"}
RISK_AR = {"low": "منخفضة", "medium": "متوسطة", "high": "مرتفعة", None: "غير معروفة"}


def _position_value(position: dict | None, spot: float | None, fx: float) -> dict | None:
    if not position or not spot:
        return None
    items = position.get("holdings") or []
    total_g24, value, cost = 0.0, 0.0, 0.0
    have_cost = True
    for it in items[:20]:
        k = normalize_karat(it.get("karat", "24K"))
        g = float(it.get("grams") or 0)
        if g <= 0 or g > 1e6:
            continue
        value += gram_price(spot, k, fx) * g
        if it.get("avg_cost") is None:
            have_cost = False
        else:
            cost += float(it["avg_cost"]) * g
    if value <= 0:
        return None
    out = {"market_value": round(value, 2)}
    if have_cost and cost > 0:
        out["cost"] = round(cost, 2)
        out["unrealized_pl"] = round(value - cost, 2)
        out["unrealized_pl_pct"] = round(100 * (value / cost - 1), 2)
    return out


def advise(question: str, analysis: dict, spot: float | None = None, fx: float = 1.0,
           position: dict | None = None) -> dict:
    question = question if question in QUESTIONS else "now"
    pos = _position_value(position, spot, fx)
    has_pos = pos is not None
    hz = (analysis or {}).get("horizons") or {}
    risk = ((analysis or {}).get("risk") or {}).get("level")
    pick = next((hz[k] for k in ORDER if k in hz and not hz[k].get("abstain")), None)
    reasons = [r for r in (analysis or {}).get("reasons", []) if r.get("code") not in ("MARKET_CLOSED",)]

    if not analysis or not analysis.get("available") or pick is None:
        codes = sorted({c for h in hz.values() for c in h.get("abstain_reasons", [])})
        why_ar = "لا توجد إشارة موثوقة الآن: "
        why_en = "No reliable signal right now: "
        if "DATA_STALE" in codes:
            why_ar += "بيانات السعر غير حديثة."
            why_en += "price data is not current."
        elif "MODEL_NOT_SIGNIFICANT" in codes:
            why_ar += "النماذج لم تتفوق إحصائياً على التخمين البسيط في الاختبار التاريخي."
            why_en += "models did not beat a naive baseline with statistical significance in backtests."
        else:
            why_ar += "الإشارة ضعيفة أو ظروف السوق غير معتادة."
            why_en += "the signal is weak or market conditions are unusual."
        return {"action": "no_recommendation", "question": question, "direction": "none",
                "confidence": None, "risk": risk, "horizon": None,
                "reason": {"ar": why_ar, "en": why_en}, "abstain_reasons": codes,
                "position": pos, "disclaimer": (analysis or {}).get("disclaimer")}

    d = pick["direction"]
    if d == "up":
        action = {"buy": "wait" if risk == "high" else "buy", "sell": "hold",
                  "now": "hold" if has_pos else ("wait" if risk == "high" else "buy")}[question]
    else:
        action = {"buy": "wait", "sell": "sell" if has_pos else "wait",
                  "now": "sell" if has_pos else "wait"}[question]
    h = pick["horizon"]
    conf = pick.get("confidence")
    oos = (pick.get("model") or {}).get("oos") or {}
    l1_ar = f"الاتجاه المتوقع خلال {H_AR[h]}: {'صعود' if d == 'up' else 'هبوط'} باحتمال {round(100 * conf)}٪"
    l1_en = f"Expected {H_EN[h]} direction: {d} with {round(100 * conf)}% calibrated probability"
    if oos.get("accuracy") is not None:
        l2_ar = f"دقة النموذج في الاختبار التاريخي {round(100 * oos['accuracy'])}٪ مقابل {round(100 * oos['baseline_accuracy'])}٪ للتخمين البسيط"
        l2_en = f"Backtest hit rate {round(100 * oos['accuracy'])}% vs {round(100 * oos['baseline_accuracy'])}% naive baseline"
    else:
        l2_ar, l2_en = "", ""
    top = reasons[0] if reasons else None
    l3_ar = f"المخاطرة {RISK_AR.get(risk, 'غير معروفة')}" + (f"؛ {top['ar']}" if top else "")
    l3_en = f"Risk {risk or 'unknown'}" + (f"; {top['en']}" if top else "")
    return {
        "action": action, "question": question, "direction": d, "confidence": conf, "risk": risk,
        "horizon": h,
        "reason": {"ar": "\n".join(x for x in (l1_ar, l2_ar, l3_ar) if x),
                   "en": "\n".join(x for x in (l1_en, l2_en, l3_en) if x)},
        "abstain_reasons": [], "position": pos,
        "disclaimer": analysis.get("disclaimer"),
    }
