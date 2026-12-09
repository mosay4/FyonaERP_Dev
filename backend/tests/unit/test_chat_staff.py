"""Owner 08-12: an employee with the chat permission (and access to that
customer / supplier) chats with the linked party on the business's behalf;
without the permission, revoked, or of another business: no access."""
import json
from uuid import UUID, uuid4

import pytest
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.core.database import Base
import app.main  # noqa: F401  (registers every table)
from app.domain.entities.branch_entities import BranchMember
from app.domain.entities.merchant_entities import MerchantLink
from app.domain.services import chat_service as cs


@pytest.fixture()
async def db(tmp_path):
    engine = create_async_engine(f"sqlite+aiosqlite:///{tmp_path}/chat.db")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    async with async_sessionmaker(engine, expire_on_commit=False)() as session:
        yield session
    await engine.dispose()


async def _setup(db, perms, status="active", kind="customer"):
    owner, person, staff = uuid4(), uuid4(), uuid4()
    org = uuid4()
    link = MerchantLink(merchant_org_id=org, party_kind=kind, party_id=uuid4(),
                        status="accepted", invited_by=owner, external_user_id=person)
    db.add(link)
    db.add(BranchMember(organization_id=org, user_id=staff, branch_ids="[]",
                        permissions=json.dumps(perms), status=status))
    await db.commit()
    return link, owner, person, staff


FULL = {"chat": True, "customers": True, "suppliers": True, "debts": True}


@pytest.mark.asyncio
async def test_employee_with_chat_permission_talks_for_the_business(db):
    link, owner, person, staff = await _setup(db, FULL)
    info = await cs.conversation_info(db, staff, link.id)
    assert info["side"] == "merchant" and info["is_merchant"]
    sent = await cs.send_message(db, staff, link.id, side="merchant", kind="text", text="أهلاً")
    await db.commit()
    assert sent["recipient_user_id"] == str(person)
    # The party sees it from the business; the owner sees it as the business's own.
    seen = await cs.list_messages(db, person, link.id, side="personal")
    assert [(m["text"], m["mine"]) for m in seen["messages"]] == [("أهلاً", False)]
    mine = await cs.list_messages(db, owner, link.id, side="merchant")
    assert mine["messages"][0]["mine"] is True
    # The party answers: the employee reads it and it counts as read.
    await cs.send_message(db, person, link.id, side="personal", kind="text", text="مرحبا")
    await db.commit()
    assert (await cs.conversation_info(db, staff, link.id, side="merchant"))["unread"] == 1
    assert (await cs.mark_read(db, staff, link.id))["read"] == 1
    await db.commit()
    assert (await cs.conversation_info(db, owner, link.id, side="merchant"))["unread"] == 0


@pytest.mark.parametrize("perms,status,kind", [
    ({**FULL, "chat": False}, "active", "customer"),
    ({**FULL, "customers": False}, "active", "customer"),
    ({**FULL, "suppliers": False}, "active", "supplier"),
    (FULL, "revoked", "customer"),
])
@pytest.mark.asyncio
async def test_no_chat_without_the_permission(db, perms, status, kind):
    link, *_rest, staff = await _setup(db, perms, status, kind)
    with pytest.raises(ValueError):
        await cs.conversation_info(db, staff, link.id)
    with pytest.raises(ValueError):
        await cs.send_message(db, staff, link.id, side="merchant", kind="text", text="x")


@pytest.mark.asyncio
async def test_employee_never_takes_the_party_side(db):
    link, owner, person, staff = await _setup(db, FULL)
    with pytest.raises(ValueError):
        await cs.send_message(db, staff, link.id, side="personal", kind="text", text="x")
    other = MerchantLink(merchant_org_id=uuid4(), party_kind="customer", party_id=uuid4(),
                         status="accepted", invited_by=uuid4(), external_user_id=uuid4())
    db.add(other)
    await db.commit()
    with pytest.raises(ValueError):
        await cs.conversation_info(db, staff, other.id)


@pytest.mark.asyncio
async def test_chat_permission_is_per_branch(db):
    """Owner 08-12e: chat in branch A, not in branch B — the branch the
    employee works in decides; without one, the strictest branch wins."""
    from app.core import request_branch
    from app.domain.services.branch_service import issue_scope_token
    a, b, other = uuid4(), uuid4(), uuid4()
    link, owner, person, staff = await _setup(db, FULL)
    member = (await db.execute(
        cs.select(BranchMember).where(BranchMember.user_id == staff))).scalar_one()
    member.branch_ids = json.dumps([str(a), str(b)])
    member.per_branch = json.dumps({str(a): FULL, str(b): {**FULL, "chat": False}})
    await db.commit()

    def working_in(branch):
        token = issue_scope_token(staff, link.merchant_org_id, branch, False)
        return request_branch._token.set(token)

    reset = working_in(a)
    try:
        assert await cs._is_staff(db, link, staff)
    finally:
        request_branch._token.reset(reset)
    reset = working_in(b)
    try:
        assert not await cs._is_staff(db, link, staff)
        with pytest.raises(ValueError):
            await cs.send_message(db, staff, link.id, side="merchant", kind="text", text="x")
    finally:
        request_branch._token.reset(reset)
    # A branch that is not theirs never opens it, even with a valid token.
    reset = working_in(other)
    try:
        assert not await cs._is_staff(db, link, staff)
    finally:
        request_branch._token.reset(reset)
    # No branch: B denies, so no.
    assert not await cs._is_staff(db, link, staff)
    # Turned back on in B: applies at once.
    member.per_branch = json.dumps({str(a): FULL, str(b): FULL})
    await db.commit()
    assert await cs._is_staff(db, link, staff)


@pytest.mark.asyncio
async def test_employee_who_is_also_the_linked_customer_chats_for_the_business(db):
    """Owner 09-12: the employee's own account was the linked customer — the
    chat opened from the store answered 403 («حدث خطأ غير متوقع»)."""
    owner, person, org = uuid4(), uuid4(), uuid4()
    link = MerchantLink(merchant_org_id=org, party_kind="customer", party_id=uuid4(),
                        status="accepted", invited_by=owner, external_user_id=person)
    db.add(link)
    db.add(BranchMember(organization_id=org, user_id=person, branch_ids="[]",
                        permissions=json.dumps(FULL), status="active"))
    await db.commit()
    info = await cs.conversation_info(db, person, link.id, side="merchant")
    assert info["side"] == "merchant" and info["is_merchant"]
    sent = await cs.send_message(db, person, link.id, side="merchant", kind="text", text="من المتجر")
    await db.commit()
    assert sent["recipient_user_id"] == str(person)
    # In the Personal section the same account is still the customer.
    assert (await cs.conversation_info(db, person, link.id))["side"] == "personal"
    seen = await cs.list_messages(db, person, link.id, side="personal")
    assert [(m["text"], m["mine"]) for m in seen["messages"]] == [("من المتجر", False)]
    store = await cs.list_messages(db, person, link.id, side="merchant")
    assert store["messages"][0]["mine"] is True
    # Without the chat permission the business side stays closed to them.
    member = (await db.execute(
        cs.select(BranchMember).where(BranchMember.user_id == person))).scalar_one()
    member.permissions = json.dumps({**FULL, "chat": False})
    await db.commit()
    with pytest.raises(ValueError):
        await cs.conversation_info(db, person, link.id, side="merchant")
    assert (await cs.conversation_info(db, person, link.id))["side"] == "personal"
