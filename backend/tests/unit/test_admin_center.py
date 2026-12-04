"""New admin panel: customer search, verification centre, banners by section
with daily stats, maintenance catalog, and the cookie-signed panel bridge."""

import os

import pytest
from sqlalchemy import select

from app.domain.entities.auth2_entities import OtpEvent
from app.domain.entities.auth_entities import User
from tests.unit.auth2_support import (  # noqa: F401
    PHONE, PHONE2, DeviceKey, drain, env, proof, register,
)

MASTER = "test-master-key-for-admin-center-0123456789"


async def _as_admin(env, monkeypatch):
    from app.domain.entities.auth_entities import Organization
    email = "staff-admin@fyona.test"
    async with env.factory() as db:
        org = Organization(name="Staff", slug="staff-admin-org")
        db.add(org)
        await db.flush()
        db.add(User(organization_id=org.id, full_name="Staff", email=email, role="admin",
                    is_platform_admin=True, status="active"))
        await db.commit()
    monkeypatch.setattr(env.settings, "ADMIN_MASTER_KEY", MASTER)
    monkeypatch.setattr(env.settings, "ADMIN_MASTER_EMAIL", email)
    return {"X-Admin-Master-Key": MASTER}


@pytest.mark.asyncio
async def test_search_profile_and_reveal_code(env, monkeypatch):
    await register(env, DeviceKey())
    h = await _as_admin(env, monkeypatch)
    c = env.client

    assert (await c.get("/admin/customers/search", params={"q": "x"})).status_code in (401, 403)

    r = await c.get("/admin/customers/search", params={"q": PHONE[-9:]}, headers=h)
    assert r.status_code == 200, r.text
    rows = r.json()["data"]["customers"]
    assert len(rows) == 1
    everyone = (await c.get("/admin/customers/search", headers=h)).json()["data"]["customers"]
    assert "staff-admin@fyona.test" not in [x["email"] for x in everyone]  # staff are not customers
    uid = rows[0]["id"]
    code = rows[0].get("fyona_id") or rows[0].get("public_code")
    if code:
        r = await c.get("/admin/customers/search", params={"q": code, "by": "code"}, headers=h)
        assert [x["id"] for x in r.json()["data"]["customers"]] == [uid]

    r = await c.get(f"/admin/customers/{uid}", headers=h)
    assert r.status_code == 200 and r.json()["data"]["live_otp"] == 0

    # A new sign-up whose code is still pending: support can read it out.
    dev2 = DeviceKey()
    r = await c.post("/auth2/register/start", json={
        "full_name": "عميل ثاني", "phone_e164": PHONE2, "password": "Str0ng-Passw0rd!",
        "device": dev2.payload(), "idempotency_key": "reg-admin-center"})
    assert r.status_code == 200, r.text
    cid = r.json()["challenge_id"]
    await drain(env)
    # Codes are never gathered in one global list: only inside a customer.
    assert (await c.get("/admin/otp/recent", headers=h)).status_code == 404
    r = await c.post(f"/admin/otp/{cid}/reveal", headers=h)
    assert r.status_code == 200, r.text
    assert r.json()["data"]["code"] == env.wa.last_code
    async with env.factory() as db:
        kinds = (await db.execute(select(OtpEvent.kind))).scalars().all()
    assert "admin_revealed" in kinds

    # Once used, the code can no longer be revealed.
    r = await c.post("/auth2/register/verify", json={
        "challenge_id": cid, "code": env.wa.last_code, **(await proof(env, dev2, "register_verify"))})
    assert r.status_code == 200, r.text
    assert (await c.post(f"/admin/otp/{cid}/reveal", headers=h)).status_code == 410

    # «تفعيل الحساب»: support approves the customer's waiting code and the
    # app's status poll receives it — the user types nothing.
    r = await c.post("/auth2/password/forgot", json={"phone_e164": PHONE, "idempotency_key": "fg-admin"})
    assert r.status_code == 200, r.text
    rid = r.json()["challenge_id"]
    await drain(env)
    st = (await c.post("/auth2/otp/status", json={"challenge_id": rid})).json()
    assert "code" not in st
    r = await c.post(f"/admin/customers/{uid}/activate", headers=h)
    assert r.status_code == 200 and r.json()["data"]["approved"] == 1, r.text
    st = (await c.post("/auth2/otp/status", json={"challenge_id": rid})).json()
    assert st["approved"] is True and st["code"] == env.wa.last_code


@pytest.mark.asyncio
async def test_banner_audience_and_daily_insights(env, monkeypatch):
    await register(env, DeviceKey())
    h = await _as_admin(env, monkeypatch)
    c = env.client
    r = await c.post("/admin/banners", headers=h, json={"title_key": "متجر", "text": "عرض", "audience": "business", "is_active": True})
    assert r.status_code == 201, r.text
    bid = r.json()["data"]["id"]

    personal = (await c.get("/banners")).json()["data"]["banners"]
    business = (await c.get("/banners", params={"section": "business"})).json()["data"]["banners"]
    assert bid not in [b["id"] for b in personal]
    assert bid in [b["id"] for b in business]

    for _ in range(4):
        assert (await c.post(f"/banners/{bid}/view", params={"section": "business", "platform": "android"})).status_code == 200
    await c.post(f"/banners/{bid}/click", params={"section": "business", "platform": "android"})
    await c.post(f"/banners/{bid}/watch", params={"section": "business", "platform": "ios"}, json={"seconds": 9999})

    await c.put("/admin/banners-pricing", headers=h, json={"currency": "USD", "cpm": 10, "cpc": 1, "per_day": 2, "business_factor": 2, "both_factor": 1.5})
    r = await c.get(f"/admin/banners/{bid}/insights", params={"days": 7}, headers=h)
    assert r.status_code == 200, r.text
    d = r.json()["data"]
    assert d["totals"]["views"] == 4 and d["totals"]["clicks"] == 1
    assert d["totals"]["watch_seconds"] == 3600  # clamped
    assert d["by_section"]["business"]["views"] == 4
    assert d["estimate"]["by_clicks"] == pytest.approx(2.0)  # 1 click × 1 × factor 2
    assert d["estimate"]["by_days"] == pytest.approx(28.0)

    r = await c.put(f"/admin/banners/{bid}", headers=h, json={"audience": "nonsense"})
    assert (await c.get(f"/admin/banners/{bid}", headers=h)).json()["data"]["audience"] == "business"


@pytest.mark.asyncio
async def test_business_maintenance_keys_are_kept(env, monkeypatch):
    await register(env, DeviceKey())
    h = await _as_admin(env, monkeypatch)
    c = env.client
    cat = (await c.get("/admin/maintenance/catalog", headers=h)).json()["data"]["sections"]
    biz = next(s for s in cat if s["key"] == "business")
    keys = {b["key"] for b in biz["buttons"]}
    assert {"business/sales", "business/inventory", "business/reports"} <= keys
    r = await c.put("/admin/controls", headers=h, json={
        "disabled_buttons": {"personal": [], "business": ["business/sales", "business/sales/add"]}})
    assert r.status_code == 200, r.text
    ctrl = (await c.get("/admin/controls", headers=h)).json()["data"]
    assert set(ctrl["disabled_buttons"]["business"]) == {"business/sales", "business/sales/add"}


def test_panel_password_and_cookie(monkeypatch):
    from app import admin_web as aw
    h = aw.hash_password("Very-Long-Panel-Pass-1", iterations=1000)
    assert aw.check_password("Very-Long-Panel-Pass-1", h)
    assert not aw.check_password("wrong", h)
    monkeypatch.setenv("FYONA_ADMIN_PANEL_USER", "owner")
    monkeypatch.setenv("FYONA_ADMIN_PANEL_HASH", h)
    t = aw.make_token("owner", now=1_000_000)
    assert aw.read_token(t, now=1_000_000 + 3600)["u"] == "owner"
    assert aw.read_token(t, now=1_000_000 + 31 * 86400) is None  # 30-day session
    assert aw.read_token(t[:-2] + ("A" if t[-2] != "A" else "B") + t[-1], now=1_000_100) is None
    # Changing the password invalidates every existing cookie.
    monkeypatch.setenv("FYONA_ADMIN_PANEL_HASH", aw.hash_password("Another-Pass-2", iterations=1000))
    assert aw.read_token(t, now=1_000_100) is None


@pytest.mark.asyncio
async def test_panel_login_bridge_and_lockout(env, monkeypatch):
    from httpx import ASGITransport, AsyncClient

    from app import admin_web as aw
    from app.core import database
    from app.main import app

    await register(env, DeviceKey())  # a customer; no platform admin exists yet
    monkeypatch.setenv("FYONA_ADMIN_PANEL_USER", "owner")
    monkeypatch.setenv("FYONA_ADMIN_PANEL_HASH", aw.hash_password("Panel-Pass-123456", iterations=1000))
    monkeypatch.setattr(database, "async_session_factory", env.factory)
    monkeypatch.setattr(env.settings, "ADMIN_MASTER_KEY", "")
    monkeypatch.setattr(env.settings, "ADMIN_MASTER_EMAIL", "")
    if not any(getattr(r, "path", "") == "/fyona-admin/session" for r in app.routes):
        aw.mount_admin_web(app)
    else:
        monkeypatch.setattr(env.settings, "ADMIN_MASTER_KEY", "re-mounted-key-0123456789")
    aw._identity["ready"] = False
    aw._fails.clear()

    async with AsyncClient(transport=ASGITransport(app=app), base_url="https://testserver") as c:
        assert (await c.get("/fyona-admin/api/admin/center/overview")).status_code == 401
        r = await c.get("/fyona-admin/")
        assert r.status_code == 200 and "no-store" in r.headers["cache-control"]
        assert (await c.get("/fyona-admin/assets/../../__init__.py")).status_code == 404

        r = await c.post("/fyona-admin/session", json={"username": "owner", "password": "Panel-Pass-123456"})
        assert r.status_code == 200
        ck = r.headers["set-cookie"].lower()
        assert "httponly" in ck and "secure" in ck and "samesite=strict" in ck and "max-age=2592000" in ck
        assert (await c.get("/fyona-admin/session")).json()["user"] == "owner"

        r = await c.get("/fyona-admin/api/admin/center/overview")
        assert r.status_code == 200, r.text
        assert "users" in r.json()["data"]
        async with env.factory() as db:
            admins = (await db.execute(select(User).where(User.is_platform_admin.is_(True)))).scalars().all()
        assert len(admins) == 1 and admins[0].email == "platform-admin@fyona.local"
        r = await c.put("/fyona-admin/api/admin/controls", json={"maintenance": {"all": False}},
                        headers={"origin": "https://evil.example"})
        assert r.status_code == 403
        r = await c.get("/fyona-admin/api/__file__", params={"u": "/uploads/../.env"})
        assert r.status_code == 400

        await c.delete("/fyona-admin/session")
        c.cookies.clear()
        for _ in range(5):
            assert (await c.post("/fyona-admin/session", json={"username": "owner", "password": "bad"})).status_code == 401
        r = await c.post("/fyona-admin/session", json={"username": "owner", "password": "Panel-Pass-123456"})
        assert r.status_code == 429
    aw._fails.clear()
    # The panel's private key never leaks into the environment.
    assert "ADMIN_MASTER_KEY" not in os.environ or os.environ["ADMIN_MASTER_KEY"] != env.settings.ADMIN_MASTER_KEY


def test_section_audience_by_active_package():
    from datetime import datetime, timedelta, timezone
    from types import SimpleNamespace

    from app.domain.services.section_audience import in_section
    future = (datetime.now(timezone.utc) + timedelta(days=30)).isoformat()
    past = (datetime.now(timezone.utc) - timedelta(days=1)).isoformat()
    org = lambda subs: SimpleNamespace(section_subscriptions=subs)  # noqa: E731
    biz = org({"business": {"status": "active", "end_date": future}})
    prem = org({"premium": {"status": "active", "end_date": future}})
    old = org({"business": {"status": "active", "end_date": past}})
    assert in_section(biz, "business") and not in_section(biz, "personal")
    assert in_section(prem, "business") and in_section(prem, "personal")
    assert not in_section(old, "business")


@pytest.mark.asyncio
async def test_maintenance_notices_reach_only_their_section(env, monkeypatch):
    """Owner 04-12: section/app maintenance → device push (first, at once)
    + in-app; a single button → in-app only, to that section's users."""
    from app.domain.services import push_service
    from app.workers import tasks
    await register(env, DeviceKey())
    h = await _as_admin(env, monkeypatch)
    calls = []

    async def fake_push(db, target, **kw):
        calls.append(("push", target, kw["action_payload"]))

    async def fake_fanout(notif_id, **kw):
        from app.domain.entities.admin_entities import PlatformNotification
        async with env.factory() as db:
            n = await db.get(PlatformNotification, __import__("uuid").UUID(str(notif_id)))
        calls.append(("inapp", n.target, kw["action_payload"]))

    monkeypatch.setattr(push_service, "notify_by_target", fake_push)
    monkeypatch.setattr(tasks, "_fanout_platform_notification", fake_fanout)
    c = env.client

    async def put(body):
        calls.clear()
        r = await c.put("/admin/controls", headers=h, json=body)
        assert r.status_code == 200, r.text
        return list(calls)

    # Business section off: push first, then in-app — Business users only.
    assert await put({"maintenance": {"business": True}}) == [
        ("push", "business", "maintenance-section"),
        ("inapp", "business", "maintenance-section")]
    # Back on: the same audience is told at once.
    assert await put({"maintenance": {"business": False}}) == [
        ("push", "business", "maintenance-section"),
        ("inapp", "business", "maintenance-section")]
    # Whole application: everyone.
    assert (await put({"maintenance": {"all": True}}))[0] == ("push", "all", "maintenance-section")
    await put({"maintenance": {"all": False}})
    # A Personal button: in-app only, Personal users only (no device push).
    assert await put({"disabled_buttons": {"personal": ["debts"], "business": []}}) == [
        ("inapp", "personal", "maintenance-feature")]
    # A Business button back on while a Personal one stays off.
    await put({"disabled_buttons": {"personal": ["debts"], "business": ["business/sales"]}})
    assert await put({"disabled_buttons": {"personal": ["debts"], "business": []}}) == [
        ("inapp", "business", "maintenance-feature")]


@pytest.mark.asyncio
async def test_business_audience_includes_merchant_employees(env):
    from datetime import datetime, timedelta, timezone
    from app.domain.entities.auth_entities import Organization
    from app.domain.entities.branch_entities import BranchMember
    from app.domain.services.section_audience import (
        section_audience_org_ids, section_user_ids)
    end = (datetime.now(timezone.utc) + timedelta(days=30)).isoformat()
    async with env.factory() as db:
        merchant = Organization(name="M", slug="m-aud", section_subscriptions={
            "business": {"status": "active", "end_date": end}})
        personal = Organization(name="P", slug="p-aud", section_subscriptions={
            "personal": {"status": "active", "end_date": end}})
        premium = Organization(name="S", slug="s-aud", section_subscriptions={
            "premium": {"status": "active", "end_date": end}})
        db.add_all([merchant, personal, premium])
        await db.flush()
        owner = User(organization_id=merchant.id, full_name="O", email="o-aud@fyona.test", status="active")
        worker = User(organization_id=personal.id, full_name="W", email="w-aud@fyona.test", status="active")
        solo = User(organization_id=personal.id, full_name="Solo", email="solo-aud@fyona.test", status="active")
        both = User(organization_id=premium.id, full_name="B", email="b-aud@fyona.test", status="active")
        db.add_all([owner, worker, solo, both])
        await db.flush()
        db.add(BranchMember(organization_id=merchant.id, user_id=worker.id,
                            status="active"))
        await db.commit()
        biz = set(await section_user_ids(db, "business"))
        per = set(await section_user_ids(db, "personal"))
        biz_orgs = await section_audience_org_ids(db, "business")
    assert {owner.id, worker.id, both.id} <= biz and solo.id not in biz
    assert {worker.id, solo.id, both.id} <= per and owner.id not in per
    assert {merchant.id, premium.id, personal.id} <= biz_orgs
