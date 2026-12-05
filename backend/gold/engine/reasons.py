"""Machine reason codes with short Arabic / English texts."""
from __future__ import annotations

TEXT = {
    "TREND_UP": ("الاتجاه العام صاعد خلال الأشهر الماضية", "Medium-term trend is up"),
    "TREND_DOWN": ("الاتجاه العام هابط خلال الأشهر الماضية", "Medium-term trend is down"),
    "RSI_OVERBOUGHT": ("مؤشر القوة النسبية في منطقة تشبّع شرائي", "RSI is overbought"),
    "RSI_OVERSOLD": ("مؤشر القوة النسبية في منطقة تشبّع بيعي", "RSI is oversold"),
    "REAL_YIELD_FALLING": ("العوائد الحقيقية الأمريكية تنخفض (داعم للذهب)", "US real yields are falling (supportive)"),
    "REAL_YIELD_RISING": ("العوائد الحقيقية الأمريكية ترتفع (ضاغط على الذهب)", "US real yields are rising (headwind)"),
    "USD_WEAK": ("الدولار يضعف (داعم للذهب)", "US dollar is weakening (supportive)"),
    "USD_STRONG": ("الدولار يقوى (ضاغط على الذهب)", "US dollar is strengthening (headwind)"),
    "VOL_HIGH": ("التذبذب مرتفع، المخاطرة أعلى من المعتاد", "Volatility is high; risk is elevated"),
    "VOL_LOW": ("التذبذب منخفض", "Volatility is low"),
    "NEAR_RESISTANCE": ("السعر قريب من مستوى مقاومة", "Price is near a resistance level"),
    "NEAR_SUPPORT": ("السعر قريب من مستوى دعم", "Price is near a support level"),
    "NEWS_SHOCK": ("ارتفاع غير عادي في الأخبار عن الذهب", "Unusual spike in gold news coverage"),
    "NEWS_TONE_NEGATIVE": ("نبرة الأخبار الاقتصادية سلبية", "News tone is notably negative"),
    "DRAWDOWN": ("السعر منخفض بوضوح عن أعلى مستوى خلال سنة", "Price is well below its 1-year high"),
    "MODEL_NOT_SIGNIFICANT": ("النموذج لم يتفوق بشكل مؤكد إحصائياً على التخمين البسيط", "Model did not beat the naive baseline with statistical significance"),
    "WEAK_SIGNAL": ("الإشارة ضعيفة وقريبة من 50٪", "Signal is weak (close to 50%)"),
    "DATA_STALE": ("بيانات السعر غير حديثة", "Price data is not current"),
    "REGIME_UNUSUAL": ("ظروف السوق الحالية غير معتادة مقارنة بفترة التدريب", "Current market regime is unusual vs. training data"),
    "MARKET_CLOSED": ("سوق الذهب الفوري مغلق الآن", "Spot gold market is closed"),
}


def reason(code: str, weight: float = 0.0, **data) -> dict:
    ar, en = TEXT[code]
    out = {"code": code, "ar": ar, "en": en, "weight": round(float(weight), 3)}
    if data:
        out["data"] = data
    return out
