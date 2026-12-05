"""Owner 05-12 (prompt 4/4): a bank-transfer subscription request keeps the
amount with the active plan discount; the admin list shows it with its
percent, and it is the default approval / invoice amount. Older requests (no
stored amount) keep the plan price."""

import json
import uuid

import pytest

from tests.unit.auth2_support import env  # noqa: F401


@pytest.mark.asyncio
async def test_bank_transfer_request_keeps_the_discounted_amount(env):
    from app.api.v1 import admin as adm
    from app.domain.entities.admin_entities import Plan, SubscriptionRequest

    async with env.factory() as db:
        plan = Plan(name="Business", package_type="business", price_yearly=12.99, currency="USD", is_active=True)
        db.add(plan)
        await db.commit()
        req = SubscriptionRequest(user_id=uuid.uuid4(), organization_id=uuid.uuid4(),
                                  plan_id=str(plan.id), plan_name="business", status="pending",
                                  period="yearly", currency="USD", amount=9.74, discount_percent=25)
        old = SubscriptionRequest(user_id=uuid.uuid4(), organization_id=uuid.uuid4(),
                                  plan_id=str(plan.id), plan_name="business", status="pending",
                                  period="yearly", currency="USD")
        db.add_all([req, old])
        await db.commit()
        assert await adm._plan_amount_for(db, req) == (9.74, "USD")
        assert (await adm._plan_amount_for(db, old))[0] == pytest.approx(12.99)
        res = await adm.list_subscription_requests("all", None, None, db, None)
        rows = json.loads(bytes(res.body).decode())["data"]["requests"]
        mine = next(r for r in rows if r["id"] == str(req.id))
        assert mine["amount"] == 9.74 and mine["discount_percent"] == 25
