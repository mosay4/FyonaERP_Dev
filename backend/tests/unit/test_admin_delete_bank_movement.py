"""Owner 10-12: the admin can delete a bank movement. A bank-transfer
subscription payment takes its subscription and invoice with it and puts the
request back in the requests list; a card payment is never deleted here."""
import uuid
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import HTTPException

from app.api.v1 import admin
from app.domain.services.section_entitlements import activate, active_subscriptions, subscriptions


class _Result:
    def __init__(self, rows):
        self.rows = rows

    def scalar_one_or_none(self):
        return self.rows[0] if self.rows else None

    def scalars(self):
        return self

    def first(self):
        return self.rows[0] if self.rows else None

    def all(self):
        return list(self.rows)


class _DB:
    """Answers queries in the order the endpoint makes them and records writes."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.deleted, self.added, self.commits, self.rollbacks = [], [], 0, 0

    async def execute(self, _stmt):
        return _Result(self.answers.pop(0))

    async def delete(self, obj):
        self.deleted.append(obj)

    def add(self, obj):
        self.added.append(obj)

    async def flush(self):
        pass

    async def commit(self):
        self.commits += 1

    async def rollback(self):
        self.rollbacks += 1


def _org():
    return SimpleNamespace(id=uuid.uuid4(), subscription_plan=None, subscription_status="none", subscription_start_date=None,
                           subscription_end_date=None, section_subscriptions=None, trial_end_date=None, has_used_free_plan=False)


def _case(org, invoice_start, invoice_end):
    req = SimpleNamespace(id=uuid.uuid4(), status="approved", plan_name="personal", organization_id=org.id, user_id=uuid.uuid4(),
                          reviewed_at=datetime.now(timezone.utc), reviewed_by=uuid.uuid4())
    rev = SimpleNamespace(id=uuid.uuid4(), request_id=req.id, provider_payment_id=None, plan_name="personal", amount=48.71,
                          currency="SAR", bank_account_id=uuid.uuid4())
    inv = SimpleNamespace(request_id=req.id, subscription_start_date=invoice_start, subscription_end_date=invoice_end)
    sub = SimpleNamespace(status="active", current_period_end=invoice_end)
    return req, rev, inv, sub


async def _delete(db, rev):
    with patch("app.domain.services.push_service.notify_user", new=AsyncMock()):
        return await admin.delete_accounting_entry(str(rev.id), db=db, _=None)


@pytest.mark.asyncio
async def test_deleting_the_payment_cancels_the_subscription_and_reopens_the_request():
    org = _org()
    start, end = activate(org, "personal", days=365)
    req, rev, inv, sub = _case(org, start, end)
    db = _DB([rev], [req], [org], [inv], [sub])
    await _delete(db, rev)
    assert rev in db.deleted and inv in db.deleted and db.commits == 1 and db.rollbacks == 0
    assert active_subscriptions(org) == {} and org.subscription_status == "cancelled"
    assert sub.status == "cancelled"
    assert req.status == "pending" and req.reviewed_at is None and req.reviewed_by is None
    assert len(db.added) == 1                                  # the customer is told, once


@pytest.mark.asyncio
async def test_deleting_a_renewal_takes_back_only_the_added_period():
    org = _org()
    now = datetime.now(timezone.utc)
    _, first_end = activate(org, "personal", days=365, now=now - timedelta(days=100))     # paid earlier, still running
    _, new_end = activate(org, "personal", days=365)                                      # the renewal being deleted
    assert new_end == first_end + timedelta(days=365)
    req, rev, inv, sub = _case(org, first_end, new_end)
    db = _DB([rev], [req], [org], [inv], [sub])
    await _delete(db, rev)
    still = active_subscriptions(org)
    assert "personal" in still and subscriptions(org)["personal"]["end_date"] == first_end.isoformat()
    assert org.subscription_end_date == first_end and sub.status == "active" and sub.current_period_end == first_end
    assert req.status == "pending" and rev in db.deleted and inv in db.deleted


@pytest.mark.asyncio
async def test_card_payments_and_unknown_rows_are_not_deleted():
    stripe_row = SimpleNamespace(id=uuid.uuid4(), request_id=None, provider_payment_id="pi_123", plan_name="personal")
    db = _DB([stripe_row])
    with pytest.raises(HTTPException) as e:
        await _delete(db, stripe_row)
    assert e.value.status_code == 400 and not db.deleted and db.commits == 0
    db = _DB([])
    with pytest.raises(HTTPException) as e:
        await admin.delete_accounting_entry(str(uuid.uuid4()), db=db, _=None)
    assert e.value.status_code == 404
    with pytest.raises(HTTPException) as e:
        await admin.delete_accounting_entry("not-an-id", db=_DB(), _=None)
    assert e.value.status_code == 404


@pytest.mark.asyncio
async def test_a_failure_midway_changes_nothing_and_manual_operations_delete_cleanly():
    org = _org()
    start, end = activate(org, "personal", days=30)
    req, rev, inv, sub = _case(org, start, end)
    db = _DB([rev], [req], [org], [inv], [sub])
    db.commit = AsyncMock(side_effect=RuntimeError("db down"))
    with pytest.raises(HTTPException) as e:
        await _delete(db, rev)
    assert e.value.status_code == 500 and db.rollbacks == 1

    op = SimpleNamespace(id=uuid.uuid4(), type="withdraw", amount=10, currency="SAR", bank_account_id=uuid.uuid4())
    db = _DB([op])
    await admin.delete_admin_operation(str(op.id), db=db, _=None)
    assert db.deleted == [op] and db.commits == 1
    with pytest.raises(HTTPException) as e:
        await admin.delete_admin_operation(str(uuid.uuid4()), db=_DB([]), _=None)
    assert e.value.status_code == 404
