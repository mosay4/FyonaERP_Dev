"""Chat safety (App Store 1.2): either side can block (nobody can send while
blocked; the blocker can unblock) and report objectionable content to the
platform admins, optionally blocking at the same time. Outsiders can do neither."""
from uuid import uuid4

import pytest
from sqlalchemy import select
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.core.database import Base
import app.main  # noqa: F401  (registers every table)
from app.domain.entities.chat_entities import ChatReport
from app.domain.entities.merchant_entities import MerchantLink
from app.domain.services import chat_service as cs, push_service


@pytest.fixture()
async def db(tmp_path, monkeypatch):
    engine = create_async_engine(f"sqlite+aiosqlite:///{tmp_path}/chat.db")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    admin_pushes = []

    async def _admins(_db, **kw):
        admin_pushes.append(kw)

    monkeypatch.setattr(push_service, "notify_platform_admins", _admins)
    async with async_sessionmaker(engine, expire_on_commit=False)() as session:
        session.admin_pushes = admin_pushes
        yield session
    await engine.dispose()


async def _link(db):
    merchant, person = uuid4(), uuid4()
    link = MerchantLink(merchant_org_id=uuid4(), party_kind="customer", party_id=uuid4(),
                        status="accepted", invited_by=merchant, external_user_id=person)
    db.add(link)
    await db.commit()
    return link, merchant, person


async def _send(db, user, link, side):
    return await cs.send_message(db, user, link.id, side=side, kind="text", text="hi")


@pytest.mark.asyncio
async def test_block_stops_both_sides_and_only_the_blocker_unblocks(db):
    link, merchant, person = await _link(db)
    await _send(db, person, link, "personal")
    state = await cs.set_block(db, person, link.id, True)
    assert state == {"blocked": True, "blocked_by_me": True}
    for user, side in ((merchant, "merchant"), (person, "personal")):
        with pytest.raises(ValueError, match="chat_blocked"):
            await _send(db, user, link, side)
    info = await cs.conversation_info(db, merchant, link.id, "merchant")
    assert info["blocked"] is True and info["blocked_by_me"] is False
    # The merchant's "unblock" removes nothing of the person's block.
    await cs.set_block(db, merchant, link.id, False)
    with pytest.raises(ValueError):
        await _send(db, merchant, link, "merchant")
    await cs.set_block(db, person, link.id, False)
    await _send(db, merchant, link, "merchant")


@pytest.mark.asyncio
async def test_report_reaches_admins_with_the_reported_text_and_can_block(db):
    link, merchant, person = await _link(db)
    res = await cs.report(db, person, link.id, reason="abuse", excerpt="x" * 1500, block=True)
    await db.commit()
    row = (await db.execute(select(ChatReport))).scalar_one()
    assert row.reporter_user_id == person and row.reported_user_id == merchant
    assert len(row.excerpt) == 1000 and row.status == "open"
    assert res["blocked_by_me"] is True
    assert len(db.admin_pushes) == 1
    with pytest.raises(ValueError):
        await cs.report(db, person, link.id, reason="made-up")


@pytest.mark.asyncio
async def test_outsiders_cannot_block_or_report(db):
    link, _, _ = await _link(db)
    with pytest.raises(ValueError):
        await cs.set_block(db, uuid4(), link.id, True)
    with pytest.raises(ValueError):
        await cs.report(db, uuid4(), link.id, reason="spam")
