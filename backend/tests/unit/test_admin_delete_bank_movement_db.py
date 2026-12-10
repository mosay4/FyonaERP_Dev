"""The same deletion against a real PostgreSQL (the throw-away test database):
proves the statements, locks and the single transaction, not only the logic."""
import os
import uuid
from datetime import datetime, timezone
from unittest.mock import AsyncMock, patch

import pytest
from sqlalchemy import select, text
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

# runs under tools/claude/backend_tests.sh (its own throw-away PostgreSQL); skipped elsewhere
pytestmark = pytest.mark.skipif(not os.environ.get("FYONA_TEST_CUTOVER_SOCKET"), reason="needs the throw-away PostgreSQL")


@pytest.mark.asyncio
async def test_delete_entry_on_postgres_cancels_subscription_and_reopens_request():
    import app.main  # noqa: F401 — registers every model, so the schema can be created whole
    from app.api.v1 import admin
    from app.core.database import Base
    from app.domain.entities.admin_entities import AdminOperation, SubscriptionRequest, SubscriptionRevenue
    from app.domain.entities.subscription_invoice_entities import SubscriptionInvoice
    from app.domain.services.section_entitlements import activate, active_subscriptions

    Organization, StripeSubscription = admin.Organization, admin.StripeSubscription
    engine = create_async_engine(os.environ["DATABASE_URL"])
    async with engine.begin() as c:
        await c.execute(text("SET session_replication_role = replica"))      # fixture rows without their parents
        await c.run_sync(lambda sync: Base.metadata.create_all(sync))
    Session = async_sessionmaker(engine, expire_on_commit=False)
    org_id, user_id, req_id = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    async with Session() as s:
        await s.execute(text("SET session_replication_role = replica"))
        org = Organization(id=org_id, name="اختبار الحذف", slug="t-" + org_id.hex[:10])
        start, end = activate(org, "personal", days=365)
        s.add(org)
        s.add(SubscriptionRequest(id=req_id, organization_id=org_id, user_id=user_id, plan_id="1", plan_name="personal", status="approved",
                                  reviewed_at=datetime.now(timezone.utc)))
        rev = SubscriptionRevenue(request_id=req_id, organization_id=org_id, user_id=user_id, plan_name="personal",
                                  period="yearly", amount=48.71, currency="SAR")
        s.add(rev)
        s.add(SubscriptionInvoice(invoice_number="T-" + uuid.uuid4().hex[:8], organization_id=org_id, user_id=user_id,
                                  request_id=req_id, plan_name="personal", period="yearly", amount=48.71, currency="SAR",
                                  status="paid", subscription_start_date=start, subscription_end_date=end))
        s.add(StripeSubscription(user_id=user_id, organization_id=org_id, plan_name="personal", status="active",
                                 current_period_start=start, current_period_end=end))
        op = AdminOperation(type="deposit", amount=5, currency="SAR", bank_name="x")
        s.add(op)
        await s.commit()
        rev_id, op_id = rev.id, op.id

    async with Session() as s:
        await s.execute(text("SET session_replication_role = replica"))
        with patch("app.domain.services.push_service.notify_user", new=AsyncMock()):
            await admin.delete_accounting_entry(str(rev_id), db=s, _=None)
        await admin.delete_admin_operation(str(op_id), db=s, _=None)

    async with Session() as s:
        assert (await s.execute(select(SubscriptionRevenue).where(SubscriptionRevenue.id == rev_id))).scalar_one_or_none() is None
        assert (await s.execute(select(SubscriptionInvoice).where(SubscriptionInvoice.request_id == req_id))).scalar_one_or_none() is None
        assert (await s.execute(select(AdminOperation).where(AdminOperation.id == op_id))).scalar_one_or_none() is None
        req = (await s.execute(select(SubscriptionRequest).where(SubscriptionRequest.id == req_id))).scalar_one()
        org = (await s.execute(select(Organization).where(Organization.id == org_id))).scalar_one()
        sub = (await s.execute(select(StripeSubscription).where(StripeSubscription.organization_id == org_id))).scalar_one()
        assert req.status == "pending" and req.reviewed_at is None
        assert active_subscriptions(org) == {} and org.subscription_status == "cancelled" and sub.status == "cancelled"
    await engine.dispose()


@pytest.mark.asyncio
async def test_connected_now_counter_writes_and_counts_on_postgres():
    from app.core import online_presence as op

    engine = create_async_engine(os.environ["DATABASE_URL"])
    Session = async_sessionmaker(engine, expire_on_commit=False)
    op._seen.clear()
    op._ready = False
    op._last_prune = 0.0
    import time
    now = time.time()
    tag = uuid.uuid4().hex[:8]
    op.mark(f"{tag}-a", now)
    op.mark(f"{tag}-b", now - 3600)           # an hour ago: connected today, not now
    assert await op.flush(Session) == 2
    op.mark(f"{tag}-b", now - 7200)           # an older mark never moves the time back
    op.mark(f"{tag}-a", now)
    assert await op.flush(Session) == 2
    async with Session() as s:
        row = (await s.execute(text(
            "select count(*) filter (where last_seen > now() - interval '5 minutes'), count(*) from online_presence "
            "where user_id like :t"), {"t": tag + "%"})).one()
        assert tuple(row) == (1, 2)
        old = (await s.execute(text("select extract(epoch from now() - last_seen) from online_presence where user_id = :u"),
                               {"u": f"{tag}-b"})).scalar()
        assert 3500 < float(old) < 3700
    await engine.dispose()
