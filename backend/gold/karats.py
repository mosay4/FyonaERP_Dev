"""Karat purities and per-gram price math.

price_per_gram = spot_usd_per_troy_oz / 31.1034768 * purity * fx

Purities are the common millesimal fineness hallmarks used by Gulf / Middle
East and international jewelers (24K is quoted at 999 fineness, the usual
retail/bullion standard, not the theoretical 1.000):

=====  ========  =========================================
Karat  Fineness  Notes
=====  ========  =========================================
24K    0.999     bullion bars / coins ("999")
22K    0.916     "916" (22/24 = 0.9167 rounded down)
21K    0.875     "875", most common in Saudi Arabia, Egypt
18K    0.750     "750"
14K    0.585     "585" (14/24 = 0.583; hallmark is 585)
12K    0.500     "500"
10K    0.417     "417"
9K     0.375     "375"
=====  ========  =========================================
"""
from __future__ import annotations

TROY_OUNCE_GRAMS = 31.1034768

PURITY: dict[str, float] = {
    "24K": 0.999,
    "22K": 0.916,
    "21K": 0.875,
    "18K": 0.750,
    "14K": 0.585,
    "12K": 0.500,
    "10K": 0.417,
    "9K": 0.375,
}
KARATS = list(PURITY)


def normalize_karat(k: str | int) -> str:
    s = str(k).strip().upper().replace("KT", "K").replace("CT", "K")
    if not s.endswith("K"):
        s += "K"
    if s not in PURITY:
        raise ValueError(f"unknown karat {k!r}")
    return s


def gram_price(spot_usd_oz: float, karat: str = "24K", fx: float = 1.0) -> float:
    """Price of one gram of ``karat`` gold in the currency with rate ``fx``
    (units of that currency per 1 USD)."""
    return spot_usd_oz / TROY_OUNCE_GRAMS * PURITY[normalize_karat(karat)] * fx


def karat_table(spot_usd_oz: float, fx: float = 1.0, digits: int = 4) -> dict[str, float]:
    return {k: round(gram_price(spot_usd_oz, k, fx), digits) for k in KARATS}
