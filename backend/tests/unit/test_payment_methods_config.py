"""Owner 11-12: admin switches for payment methods + editable transfer accounts."""

import pytest

from app.domain.services import payment_methods_config as pmc


def test_defaults_are_what_the_app_showed_with_the_new_international_number():
    m = pmc.merged(None, stripe_enabled=True)
    assert m["bank_transfer"] is True and m["apple"] is True and m["stripe"] is True
    ids = [a["id"] for a in m["accounts"]]
    assert ids == ["qutaibi", "kuraimi", "jeeb", "network", "shamcash", "western_union"]
    wu = next(a for a in m["accounts"] if a["id"] == "western_union")
    assert wu["number"] == "780141191"
    assert all(a["enabled"] for a in m["accounts"])


def test_stripe_switch_comes_from_the_live_stripe_setting_only():
    stored = {"stripe": True}  # never stored here; ignored
    assert pmc.merged(stored, stripe_enabled=False)["stripe"] is False


def test_admin_edits_name_number_and_switches_one_account_off():
    update, stripe = pmc.clean_update({
        "accounts": [{"id": "shamcash", "enabled": False},
                     {"id": "jeeb", "number": " 111222 ", "holder": "FYONA"}],
        "apple": False,
    })
    assert stripe is None
    stored = pmc.apply({}, update)
    m = pmc.merged(stored, stripe_enabled=True)
    by = {a["id"]: a for a in m["accounts"]}
    assert by["shamcash"]["enabled"] is False
    assert by["jeeb"]["number"] == "111222" and by["jeeb"]["holder"] == "FYONA"
    assert by["kuraimi"]["number"] == "1312423"  # untouched
    assert m["apple"] is False
    # a later update keeps the earlier one
    stored = pmc.apply(stored, pmc.clean_update({"accounts": [{"id": "jeeb", "enabled": False}]})[0])
    by = {a["id"]: a for a in pmc.merged(stored, True)["accounts"]}
    assert by["jeeb"]["number"] == "111222" and by["jeeb"]["enabled"] is False


@pytest.mark.parametrize("body", [
    {"accounts": [{"id": "unknown"}]},
    {"accounts": [{"id": "jeeb", "number": ""}]},
    {"accounts": [{"id": "jeeb", "number": "x" * 121}]},
    {"accounts": [{"id": "jeeb", "enabled": "no"}]},
    {"bank_transfer": "off"},
    {"stripe": 1},
    [],
])
def test_bad_updates_are_refused(body):
    with pytest.raises(ValueError):
        pmc.clean_update(body)


def test_stripe_switch_is_returned_for_the_stripe_setting():
    assert pmc.clean_update({"stripe": False}) == ({}, False)


def test_bank_transfer_closed_when_switched_off_or_every_account_off():
    assert pmc.bank_transfer_open(None) is True
    assert pmc.bank_transfer_open({"bank_transfer": False}) is False
    all_off = {"accounts": [{"id": a["id"], "enabled": False} for a in pmc.DEFAULT_ACCOUNTS]}
    assert pmc.bank_transfer_open(all_off) is False
