"""Admin changes a customer's package (owner 10-12): the running subscription
moves to the new package with the SAME end date, its approved request and
billing row follow, and no money row is touched. Real PostgreSQL."""
import os
import uuid
from datetime import datetime, timezone
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import HTTPException
from sqlalchemy import select, text
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

pytestmark = pytest.mark.skipif(not os.environ.get("FYONA_TEST_CUTOVER_SOCKET"), reason="needs the throw-away PostgreSQL")


async def _setup():
    import app.main  # noqa: F401
    from app.core.database import Base

    engine = create_async_engine(os.environ["DATABASE_URL"])
    async with engine.begin() as c:
        await c.execute(text("SET session_replication_role = replica"))
        await c.run_sync(lambda sync: Base.metadata.create_all(sync))
    return engine, async_sessionmaker(engine, expire_on_commit=False)


@pytest.mark.asyncio
async def test_change_plan_keeps_period_moves_request_and_keeps_money():
    from app.api.v1 import admin
    from app.domain.entities.admin_entities import Plan, SubscriptionRequest, SubscriptionRevenue
    from app.domain.services.section_entitlements import activate, active_subscriptions

    engine, Session = await _setup()
    Organization, StripeSubscription = admin.Organization, admin.StripeSubscription
    org_id, user_id, req_id = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    async with Session() as s:
        await s.execute(text("SET session_replication_role = replica"))
        biz = Plan(name="باقة الأعمال " + uuid.uuid4().hex[:4], name_en="Business", package_type="business", is_active=True)
        s.add(biz)
        org = Organization(id=org_id, name="اختبار تغيير الباقة", slug="c-" + org_id.hex[:10])
        start, end = activate(org, "personal", days=200)
        s.add(org)
        s.add(SubscriptionRequest(id=req_id, organization_id=org_id, user_id=user_id, plan_id="1", plan_name="personal",
                                  status="approved", reviewed_at=datetime.now(timezone.utc)))
        s.add(SubscriptionRevenue(request_id=req_id, organization_id=org_id, user_id=user_id, plan_name="personal",
                                  period="yearly", amount=1, currency="SAR"))
        s.add(StripeSubscription(user_id=user_id, organization_id=org_id, plan_name="personal", status="active",
                                 current_period_start=start, current_period_end=end))
        await s.commit()
        biz_id = biz.id

    async with Session() as s:
        await s.execute(text("SET session_replication_role = replica"))
        with patch("app.domain.services.push_service.notify_user", new=AsyncMock()), \
             patch.object(admin, "_signal_subscription_changed", new=AsyncMock()):
            out = await admin.change_request_plan(str(req_id), admin.ChangePlanBody(plan_id=str(biz_id)), db=s, _=None)

    async with Session() as s:
        org = (await s.execute(select(Organization).where(Organization.id == org_id))).scalar_one()
        req = (await s.execute(select(SubscriptionRequest).where(SubscriptionRequest.id == req_id))).scalar_one()
        sub = (await s.execute(select(StripeSubscription).where(StripeSubscription.organization_id == org_id))).scalar_one()
        rev = (await s.execute(select(SubscriptionRevenue).where(SubscriptionRevenue.request_id == req_id))).scalar_one()
        active = active_subscriptions(org)
        assert set(active) == {"business"}
        assert datetime.fromisoformat(active["business"]["end_date"]) == end
        assert org.section_subscriptions["personal"]["status"] == "cancelled"
        assert req.plan_name == "business" and req.plan_id == str(biz_id) and req.status == "approved"
        assert sub.plan_name == "business" and sub.status == "active"
        assert float(rev.amount) == 1 and rev.plan_name == "personal"      # the money record is untouched
    assert b'"to":"business"' in out.body

    # Same package again, or no running package: refused, nothing changes.
    async with Session() as s:
        with pytest.raises(HTTPException) as e:
            await admin.change_org_plan(str(org_id), admin.ChangePlanBody(from_plan="business", to_plan="business"), db=s, _=None)
        assert e.value.status_code == 400
    async with Session() as s:
        with pytest.raises(HTTPException) as e:
            await admin.change_org_plan(str(org_id), admin.ChangePlanBody(from_plan="personal", to_plan="premium"), db=s, _=None)
        assert e.value.status_code == 400

    # Org route: business → premium keeps the same end date.
    async with Session() as s:
        await s.execute(text("SET session_replication_role = replica"))
        with patch("app.domain.services.push_service.notify_user", new=AsyncMock()), \
             patch.object(admin, "_signal_subscription_changed", new=AsyncMock()):
            await admin.change_org_plan(str(org_id), admin.ChangePlanBody(from_plan="business", to_plan="premium"), db=s, _=None)
    async with Session() as s:
        org = (await s.execute(select(Organization).where(Organization.id == org_id))).scalar_one()
        active = active_subscriptions(org)
        assert set(active) == {"premium"} and datetime.fromisoformat(active["premium"]["end_date"]) == end
        assert org.subscription_plan == "premium"
    await engine.dispose()
