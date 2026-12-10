"""Old and new Syrian pound always have a rate (owner, 10-12): both come from
the single SYP figure providers publish — 1 new pound = 100 old pounds."""
from app.domain.services.currency_service import CentralFXEngine


def _engine():
    return CentralFXEngine()


def test_both_pounds_are_derived_from_the_new_pound_figure():
    rates = {"USD": 1.0, "SYP": 121.738615, "SAR": 3.75}
    obs = {"SYP": {"observed_at": "2026-12-10T14:13:37+00:00", "provider": "exchangerate-api.com", "source": "auto"}}
    e = _engine()
    e._derive_syrian_pounds(rates, obs)
    assert rates["SYP_NEW"] == 121.738615 and rates["SYP_OLD"] == 12173.8615
    assert obs["SYP_OLD"]["derived_from"] == "SYP" and obs["SYP_NEW"]["provider"] == "exchangerate-api.com"
    # 1,000,000 old pounds and 10,000 new pounds are the same money
    old = e._find_rate("SYP_OLD", "USD", rates, {}, {})
    new = e._find_rate("SYP_NEW", "USD", rates, {}, {})
    assert abs(1_000_000 * old - 10_000 * new) < 1e-6
    assert abs(e._find_rate("SYP_NEW", "SYP_OLD", rates, {}, {}) - 100) < 1e-9


def test_a_source_still_quoting_the_old_pound_gives_the_same_result():
    rates = {"USD": 1.0, "SYP": 12173.8615}
    _engine()._derive_syrian_pounds(rates)
    assert abs(rates["SYP_NEW"] - 121.738615) < 1e-6 and abs(rates["SYP_OLD"] - 12173.8615) < 1e-6


def test_admin_figures_win_and_missing_source_invents_nothing():
    rates = {"USD": 1.0, "SYP": 121.0, "SYP_OLD": 12500.0}
    _engine()._derive_syrian_pounds(rates)
    assert rates["SYP_OLD"] == 12500.0 and rates["SYP_NEW"] == 121.0
    empty = {"USD": 1.0}
    _engine()._derive_syrian_pounds(empty)
    assert "SYP_OLD" not in empty and "SYP_NEW" not in empty
