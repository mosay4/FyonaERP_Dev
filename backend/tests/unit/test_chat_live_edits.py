"""Owner 07-12h: an edit or deletion reaches the other side's open chat at
once, and a forward read whose cursor the server already forgot (it deletes
read messages) still returns the newer messages instead of failing."""
from datetime import timedelta
from uuid import UUID, uuid4

import pytest
from sqlalchemy import update
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.core.database import Base
import app.main  # noqa: F401  (registers every table)
from app.domain.entities.chat_entities import ChatMessage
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


async def _link(db):
    merchant, person = uuid4(), uuid4()
    link = MerchantLink(merchant_org_id=uuid4(), party_kind="customer", party_id=uuid4(),
                        status="accepted", invited_by=merchant, external_user_id=person)
    db.add(link)
    await db.commit()
    return link, merchant, person


async def _send(db, user, link, side, text):
    out = await cs.send_message(db, user, link.id, side=side, kind="text", text=text)
    await db.commit()
    return {**out["message"], "id": UUID(out["message"]["id"])}


@pytest.mark.asyncio
async def test_edit_and_delete_come_back_as_changes(db):
    link, merchant, person = await _link(db)
    first = await _send(db, person, link, "personal", "hello")
    second = await _send(db, person, link, "personal", "bye")
    since = cs._now() - timedelta(seconds=1)
    await cs.edit_message(db, person, link.id, first["id"], "hello again")
    await cs.delete_message(db, person, link.id, second["id"])
    await db.commit()
    page = await cs.list_messages(db, merchant, link.id, side="merchant",
                                  after_id=second["id"], changes_since=since)
    assert page["messages"] == []
    changed = {UUID(m["id"]): m for m in page["changed"]}
    assert changed[first["id"]]["text"] == "hello again" and changed[first["id"]]["edited"]
    assert changed[second["id"]]["deleted"] is True
    assert page["now"]
    # Nothing new after the answer's own time.
    later = await cs.list_messages(db, merchant, link.id, side="merchant",
                                   after_id=second["id"], changes_since=cs._now())
    assert later["changed"] == []


@pytest.mark.asyncio
async def test_forgotten_cursor_still_returns_newer_messages(db):
    link, merchant, person = await _link(db)
    gone = await _send(db, person, link, "personal", "old")
    await _send(db, person, link, "personal", "new")
    from sqlalchemy import delete
    await db.execute(delete(ChatMessage).where(ChatMessage.id == gone["id"]))
    await db.commit()
    page = await cs.list_messages(db, merchant, link.id, side="merchant", after_id=gone["id"])
    assert [m["text"] for m in page["messages"]] == ["new"]
    around = await cs.list_messages(db, merchant, link.id, side="merchant", around_id=gone["id"])
    assert around["messages"] == []


@pytest.mark.asyncio
async def test_read_message_kept_while_it_can_still_be_edited(db):
    link, merchant, person = await _link(db)
    msg = await _send(db, person, link, "personal", "x")
    await db.execute(update(ChatMessage).where(ChatMessage.id == msg["id"])
                     .values(read_at=cs._now() - timedelta(minutes=20)))
    await db.commit()
    await cs.purge_delivered(db, link.id)
    await db.commit()
    assert await db.get(ChatMessage, msg["id"]) is not None
    await db.execute(update(ChatMessage).where(ChatMessage.id == msg["id"])
                     .values(created_at=cs._now() - timedelta(minutes=60)))
    await db.commit()
    await cs.purge_delivered(db, link.id)
    await db.commit()
    db.expire_all()
    assert await db.get(ChatMessage, msg["id"]) is None
