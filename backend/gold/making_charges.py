"""Making-charge (المصنعية) estimator. ALWAYS an estimate.

Raw gold value, making charge and resale value are kept separate:

* raw_gold_value  = grams x gram_price(karat) in the chosen currency
* making_charge   = per-country range (per gram in local currency, or % of
                    raw value); paid on purchase, NOT recoverable on resale
* resale_value    = raw_gold_value x (1 - typical buy-back discount)

Basis per country (``basis`` field in each answer):

* ``sourced``: AE - Gulf News (2024) reports Dh3-30 per gram for UAE
  jewellery, simple designs often AED 10-20/g (Angel One);
  IN - Indian consumer-finance guides (ClearTax, BankBazaar) give ~5-30 %
  of gold value (wastage + making).
* ``regional_default``: SA, KW, QA, BH, OM use the UAE per-gram range
  (converted at the AED/USD peg into local currency) - no country-specific
  published range was found. YE, IQ, SY, JO, EG, MA, TR use a MENA default of
  3-15 % of gold value - unsourced.
* US, GB: Western retail jewellery mark-ups vary enormously (often 20-100 %+
  over melt) - unsourced, very wide range.
* coins / bars: dealer premiums of ~2-6 % (coins) and ~0.5-3 % (bars) over
  spot are typical in international bullion markets - general estimate.
* buy-back discounts (jewellery 2-8 %, coins 1-3 %, bars 0.5-2 %) - general
  estimate, unsourced.

VAT: Saudi Arabia 15 % on jewellery, UAE 5 % on jewellery incl. making
charges (Gulf News, ksaexpats). VAT is not included in the numbers.
"""
from __future__ import annotations

from .karats import gram_price, normalize_karat

AED_PER_USD = 3.6725  # official peg

SOURCES = {
    "AE": ["https://gulfnews.com/business/retail/buying-gold-in-the-uae-how-making-charges-affect-your-profits-when-selling-1.500694154",
           "https://www.angelone.in/news/are-jewellery-making-charges-lower-in-dubai-gold-souk-or-india"],
    "IN": ["https://cleartax.in/s/gold-making-charges",
           "https://www.bankbazaar.com/gold-rate/making-and-wastage-charges-gold-jewellery.html"],
}

# kind: "per_gram_usd" (range expressed in USD/g, converted to the request
# currency) or "pct" (percent of raw gold value)
JEWELRY = {
    "AE": {"kind": "per_gram_usd", "low": 3 / AED_PER_USD, "mid": 12 / AED_PER_USD, "high": 30 / AED_PER_USD,
           "basis": "sourced", "local_quote": "AED 3-30 per gram (simple designs ~10-20)"},
    "IN": {"kind": "pct", "low": 5, "mid": 12, "high": 30, "basis": "sourced"},
    "US": {"kind": "pct", "low": 20, "mid": 50, "high": 100, "basis": "unsourced_estimate"},
    "GB": {"kind": "pct", "low": 20, "mid": 50, "high": 100, "basis": "unsourced_estimate"},
}
GCC = ("SA", "KW", "QA", "BH", "OM")
MENA = ("YE", "IQ", "SY", "JO", "EG", "MA", "TR")
for _c in GCC:
    JEWELRY[_c] = dict(JEWELRY["AE"], basis="regional_default", local_quote=None,
                       note="UAE published range applied (no country-specific source found)")
for _c in MENA:
    JEWELRY[_c] = {"kind": "pct", "low": 3, "mid": 8, "high": 15, "basis": "regional_default",
                   "note": "MENA default, unsourced"}
DEFAULT_JEWELRY = {"kind": "pct", "low": 5, "mid": 12, "high": 25, "basis": "regional_default",
                   "note": "global default, unsourced"}
COINS = {"kind": "pct", "low": 2, "mid": 4, "high": 6, "basis": "general_estimate"}
BARS = {"kind": "pct", "low": 0.5, "mid": 1.5, "high": 3, "basis": "general_estimate"}
BUYBACK_PCT = {"jewelry": (2, 5, 8), "coins": (1, 2, 3), "bars": (0.5, 1, 2)}
VAT = {"SA": 0.15, "AE": 0.05}
COUNTRIES = sorted(set(JEWELRY) | {"default"})
TYPES = ("jewelry", "coins", "bars")


def estimate(country: str, karat: str, grams: float, item_type: str, spot_usd_oz: float,
             fx: float, currency: str) -> dict:
    country = (country or "default").upper()
    item_type = (item_type or "jewelry").lower()
    if item_type not in TYPES:
        raise ValueError("type must be jewelry, coins or bars")
    if not (0 < grams <= 100_000):
        raise ValueError("grams must be in (0, 100000]")
    karat = normalize_karat(karat)
    if item_type == "jewelry":
        rule = JEWELRY.get(country)
        used_country = country if rule else "default"
        rule = rule or DEFAULT_JEWELRY
    else:
        rule, used_country = (COINS if item_type == "coins" else BARS), country
    gp = gram_price(spot_usd_oz, karat, fx)
    raw = gp * grams

    def per_gram(v: float) -> float:
        return v * fx if rule["kind"] == "per_gram_usd" else gp * v / 100

    mc = {k: per_gram(rule[k]) for k in ("low", "mid", "high")}
    bl, bm, bh = BUYBACK_PCT[item_type]
    r2 = lambda x: round(x, 2)  # noqa: E731
    return {
        "estimate": True,
        "country": country, "country_rule": used_country, "karat": karat, "type": item_type,
        "grams": grams, "currency": currency,
        "gram_price": r2(gp),
        "raw_gold_value": r2(raw),
        "making_charge": {
            "per_gram": {k: r2(v) for k, v in mc.items()},
            "total": {k: r2(v * grams) for k, v in mc.items()},
            "method": rule["kind"],
            "pct_of_gold_value": ({k: rule[k] for k in ("low", "mid", "high")} if rule["kind"] == "pct"
                                  else {k: round(100 * mc[k] / gp, 2) for k in mc}),
            "recoverable_on_resale": False,
        },
        "price_with_making": {k: r2(raw + mc[k] * grams) for k in mc},
        "resale_value": {"low": r2(raw * (1 - bh / 100)), "mid": r2(raw * (1 - bm / 100)),
                         "high": r2(raw * (1 - bl / 100)), "buyback_discount_pct": [bl, bm, bh],
                         "basis": "general_estimate"},
        "vat_rate": VAT.get(country),
        "vat_included": False,
        "basis": rule["basis"],
        "note": rule.get("note") or rule.get("local_quote"),
        "sources": SOURCES.get(used_country if item_type == "jewelry" else "", [])
        + (SOURCES["AE"] if item_type == "jewelry" and country in GCC else []),
    }
