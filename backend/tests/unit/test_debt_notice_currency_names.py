"""Owner 07-12: Arabic notification texts show currency names, never codes."""
from app.domain.services.debt_notification_service import arabic_currency_names as f


def test_arabic_text_gets_currency_names():
    assert f("سُجّل دين جديد بقيمة 450.00 YER_OLD") == "سُجّل دين جديد بقيمة 450.00 ريال يمني قديم"
    out = f("دفعة 5 USD و 3 SAR")
    assert "USD" not in out and "SAR" not in out and "ريال سعودي" in out


def test_english_text_keeps_codes_and_unknown_words_stay():
    assert f("New debt 450 YER_OLD") == "New debt 450 YER_OLD"
    assert "FCM" in f("دفعة عبر FCM")
