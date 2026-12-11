"""Computer (Windows) edition — Merchant plan rules (owner 11-12)."""
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest

from app.domain.services import desktop_edition as desk
from app.domain.services.section_entitlements import access_snapshot, active_subscriptions

NOW = datetime(2026, 12, 11, 12, 0, tzinfo=timezone.utc)


def _org(entries=None, **kw):
    base = dict(section_subscriptions=entries, subscription_plan=None, subscription_status=None,
                subscription_start_date=None, subscription_end_date=None, trial_end_date=None,
                business_setup_completed=True, has_used_free_plan=False)
    base.update(kw)
    return SimpleNamespace(**base)


def _cfg(**trial):
    stored = {"trial": trial} if trial else None
    return desk.merged(stored)


def test_platforms():
    assert desk.is_desktop_platform("windows")
    assert desk.is_desktop_platform(" Windows ")
    assert not desk.is_desktop_platform("android")
    assert not desk.is_desktop_platform("ios")
    assert not desk.is_desktop_platform(None)
    req = SimpleNamespace(headers={"X-Device-Platform": "windows"})
    assert desk.is_desktop_request(req)
    assert not desk.is_desktop_request(SimpleNamespace(headers={}))
    assert not desk.is_desktop_request(None)


def test_config_defaults_and_update():
    cfg = desk.merged(None)
    assert cfg["name_ar"] == "اشتراك التاجر"
    assert cfg["name_en"] == "Merchant Subscription"
    assert cfg["trial"] == {"enabled": False, "days": 7}
    update = desk.clean_update({"price": "250,5", "currency": "SAR", "trial": {"enabled": True, "days": 14}})
    stored = desk.apply(None, update)
    cfg = desk.merged(stored)
    assert cfg["price"] == 250.5 and cfg["currency"] == "SAR"
    assert cfg["trial"] == {"enabled": True, "days": 14}
    # A later partial trial update keeps the other trial field.
    cfg = desk.merged(desk.apply(stored, desk.clean_update({"trial": {"enabled": False}})))
    assert cfg["trial"] == {"enabled": False, "days": 14}


@pytest.mark.parametrize("bad", [
    {"price": -1}, {"price": True}, {"currency": "XXX"}, {"duration_days": 0},
    {"trial": {"days": 91}}, {"name_ar": "  "}, {"enabled": "yes"}, [],
])
def test_config_rejects(bad):
    with pytest.raises(ValueError):
        desk.clean_update(bad)


def test_phone_plan_never_opens_the_computer():
    end = (NOW + timedelta(days=100)).isoformat()
    org = _org({"business": {"status": "active", "start_date": NOW.isoformat(), "end_date": end}})
    assert not desk.access(org, _cfg(), NOW)["active"]
    projected = desk.project_status({"status": "active", "sections": access_snapshot(org, now=NOW)["sections"]},
                                    org, _cfg(), now=NOW)
    assert projected["sections"]["business"]["active"] is False
    assert projected["sections"]["personal"]["active"] is False
    assert projected["edition"] == "desktop"
    assert projected["status"] == "none"


def test_computer_plan_never_opens_the_phone():
    org = _org({"personal": {"status": "active", "start_date": NOW.isoformat(),
                             "end_date": (NOW + timedelta(days=5)).isoformat()}},
               subscription_plan="personal", subscription_status="active")
    desk.activate(org, 365, now=NOW, device_id="dev-1")
    # Phone readers: unchanged projection, no desktop key in active sections.
    assert set(active_subscriptions(org, NOW)) == {"personal"}
    assert org.subscription_plan == "personal"
    snap = access_snapshot(org, now=NOW)
    assert snap["sections"]["business"]["active"] is False
    assert snap["sections"]["personal"]["active"] is True
    # Computer: Business open, Personal never.
    projected = desk.project_status({"sections": snap["sections"]}, org, _cfg(), now=NOW)
    assert projected["sections"]["business"] == {"active": True, "plan": "desktop",
                                                  "end_date": (NOW + timedelta(days=365)).isoformat()}
    assert projected["sections"]["personal"]["active"] is False
    assert projected["status"] == "active"
    assert org.section_subscriptions["desktop"]["device_id"] == "dev-1"


def test_renewal_extends_from_the_end():
    org = _org({})
    desk.activate(org, 10, now=NOW)
    _, end = desk.activate(org, 30, now=NOW + timedelta(days=2))
    assert end == NOW + timedelta(days=40)


def test_trial_once_and_admin_switch():
    org = _org({})
    assert not desk.access(org, _cfg(), NOW)["trial_available"]          # off by default
    cfg = _cfg(enabled=True, days=5)
    assert desk.access(org, cfg, NOW)["trial_available"]
    desk.start_trial(org, cfg, now=NOW)
    state = desk.access(org, cfg, NOW + timedelta(days=1))
    assert state["active"] and state["plan"] == "trial"
    with pytest.raises(ValueError):
        desk.start_trial(org, cfg, now=NOW + timedelta(days=1))           # once only
    assert not desk.access(org, _cfg(enabled=False), NOW + timedelta(days=1))["active"]
    assert not desk.access(org, cfg, NOW + timedelta(days=6))["active"]    # ended
    projected = desk.project_status({"sections": {}}, org, cfg, now=NOW + timedelta(days=6))
    assert projected["status"] == "expired"


def test_cancel():
    org = _org({})
    desk.activate(org, 30, now=NOW)
    desk.cancel(org, now=NOW)
    assert not desk.access(org, _cfg(), NOW)["active"]
    assert org.section_subscriptions["desktop"]["status"] == "cancelled"


def test_project_keeps_pending_off_the_phone_gate():
    org = _org({})
    projected = desk.project_status({"status": "pending", "sections": {}}, org, _cfg(),
                                    pending={"id": "r1", "status": "pending"}, now=NOW)
    assert projected["status"] == "none"
    assert projected["desktop"]["pending_request"]["id"] == "r1"
    assert projected["desktop"]["plan"]["name_en"] == "Merchant Subscription"


@pytest.mark.asyncio
async def test_workspace_allowed_merchant_or_employee():
    merchant = _org({})
    employee_org = _org({})

    class _Db:
        async def get(self, _model, _id):
            return employee_org

    employee = SimpleNamespace(organization_id="emp-org")
    cfg = _cfg()
    assert not await desk.workspace_allowed(_Db(), merchant_org=merchant, user=employee, cfg=cfg, now=NOW)
    desk.activate(employee_org, 30, now=NOW)
    assert await desk.workspace_allowed(_Db(), merchant_org=merchant, user=employee, cfg=cfg, now=NOW)
    employee_org.section_subscriptions = {}
    desk.activate(merchant, 30, now=NOW)
    assert await desk.workspace_allowed(_Db(), merchant_org=merchant, user=employee, cfg=cfg, now=NOW)


def test_merchant_check_honours_the_computer_plan_on_computers_only():
    from fastapi import HTTPException
    from app.domain.services.merchant_subscription_service import require_merchant_subscription

    org = _org({})
    desk.activate(org, 30)
    token = desk._PLATFORM.set("android")
    try:
        with pytest.raises(HTTPException):
            require_merchant_subscription(org)
        desk._PLATFORM.set("windows")
        require_merchant_subscription(org)
    finally:
        desk._PLATFORM.reset(token)
