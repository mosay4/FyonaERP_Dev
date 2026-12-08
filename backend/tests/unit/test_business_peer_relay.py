"""Merchant ↔ linked party: carried to the other side's devices, then deleted."""

import base64
import json
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from sqlalchemy import text

from app.domain.services import business_peer_relay as peer
from tests.support.peer_seal import b64, open_sealed, raw_public, seal
from tests.unit.test_qa_business_ledger import engine, _seed  # noqa: F401


@pytest.mark.asyncio
async def test_debt_updates_and_chat_reach_the_other_side_then_leave_the_server(engine):
    from sqlalchemy.ext.asyncio import async_sessionmaker
    from app.domain.entities.merchant_entities import MerchantLink

    org, merchant, branch, _ = await _seed(engine, f"m-{uuid4().hex[:20]}@example.test")
    _, customer, _, _ = await _seed(engine, f"c-{uuid4().hex[:20]}@example.test")
    link = uuid4()
    async with async_sessionmaker(engine, expire_on_commit=False).begin() as db:
        db.add(MerchantLink(id=link, merchant_org_id=org, party_kind="customer",
                            party_id=uuid4(), external_user_id=customer, status="accepted"))
    shop, phone, phone2 = uuid4(), uuid4(), uuid4()
    keys = {d: X25519PrivateKey.generate() for d in (phone, phone2)}
    async with engine.begin() as conn:
        await peer.install(conn)
        await peer.register(conn, user=merchant, device=shop)
        for d, k in keys.items():
            await peer.register(conn, user=customer, device=d,
                                public_key=b64(raw_public(k)))
        found = await peer.recipient_keys(conn, user=merchant, device=shop, link_id=link)
        assert {f["device_id"] for f in found} == {str(phone), str(phone2)}
        snap = uuid4()
        plain = b'{"debts":[]}'
        envelope = seal(plain, {f["device_id"]: base64.b64decode(f["public_key"]) for f in found},
                        str(link), str(snap))
        sent = await peer.push(conn, user=merchant, device=shop, link_id=link,
                               kind="debt_snapshot", op_id=snap, payload=envelope)
        assert sent["recipients"] == [str(customer)]
        # The server keeps only ciphertext.
        stored = await conn.scalar(text("SELECT payload FROM business_peer_transit WHERE id = :i"),
                                   {"i": snap})
        assert b"debts" not in bytes(stored)
        # The customer may chat, but never publishes the merchant's debts.
        with pytest.raises(peer.PeerDenied):
            await peer.push(conn, user=customer, device=phone, link_id=link,
                            kind="debt_snapshot", op_id=uuid4(), payload=envelope)
        for device in (phone, phone2):
            items = await peer.pull(conn, user=customer, device=device)
            assert [i["id"] for i in items] == [str(snap)]
            got = json.loads(base64.b64decode(items[0]["payload"]))
            assert open_sealed(got, keys[device], str(device), str(link), str(snap)) == plain
        assert await peer.pull(conn, user=merchant, device=shop) == []
        await peer.ack(conn, user=customer, device=phone, ids=[snap])
        assert await conn.scalar(text("SELECT COUNT(*) FROM business_peer_transit WHERE id = :i"), {"i": snap}) == 1
        await peer.ack(conn, user=customer, device=phone2, ids=[snap])
        assert await conn.scalar(text("SELECT COUNT(*) FROM business_peer_transit WHERE id = :i"), {"i": snap}) == 0
        # A stranger cannot use the link.
        _, stranger, _, _ = await _seed(engine, f"s-{uuid4().hex[:20]}@example.test")
        with pytest.raises(peer.PeerDenied):
            await peer.push(conn, user=stranger, device=uuid4(), link_id=link,
                            kind="chat", op_id=uuid4(), payload={"text": "x"})


@pytest.mark.asyncio
async def test_own_devices_state_reaches_other_devices_then_leaves_the_server(engine):
    _, user, _, _ = await _seed(engine, f"o-{uuid4().hex[:20]}@example.test")
    _, other, _, _ = await _seed(engine, f"x-{uuid4().hex[:20]}@example.test")
    a, b, c, foreign = uuid4(), uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await peer.install(conn)
        for d in (a, b, c):
            await peer.register(conn, user=user, device=d)
        await peer.register(conn, user=other, device=foreign)
        op = uuid4()
        sent = await peer.push_self(conn, user=user, device=a, kind="account_types",
                                    op_id=op, payload={"types": {"x": {"t": "savings", "at": 1}}})
        assert sent["destinations"] == 2
        # Only the same user's other devices receive it.
        assert await peer.pull(conn, user=other, device=foreign) == []
        assert await peer.pull(conn, user=user, device=a) == []
        for d in (b, c):
            assert [i["kind"] for i in await peer.pull(conn, user=user, device=d)] == ["account_types"]
            await peer.ack(conn, user=user, device=d, ids=[op])
        assert await conn.scalar(text("SELECT COUNT(*) FROM business_peer_transit WHERE id = :i"), {"i": op}) == 0
        # A device of another user can't post on this user's behalf; unknown kinds refused.
        with pytest.raises(peer.PeerDenied):
            await peer.push_self(conn, user=user, device=foreign, kind="account_types",
                                 op_id=uuid4(), payload={})
        with pytest.raises(ValueError):
            await peer.push_self(conn, user=user, device=a, kind="debt_snapshot",
                                 op_id=uuid4(), payload={})
        # Single device: nothing is stored at all.
        _, solo, _, _ = await _seed(engine, f"z-{uuid4().hex[:20]}@example.test")
        only = uuid4()
        await peer.register(conn, user=solo, device=only)
        r = await peer.push_self(conn, user=solo, device=only, kind="account_types_request",
                                 op_id=uuid4(), payload={})
        assert r["destinations"] == 0


@pytest.mark.asyncio
async def test_debt_copies_are_sealed_for_the_customer_only_and_expire(engine):
    """Security round 06-12: a readable copy is refused; the merchant's
    employees and keyless devices never receive one; nobody but the merchant
    side may list the customer's keys; undelivered copies expire at 90 days."""
    from sqlalchemy.ext.asyncio import async_sessionmaker
    from app.domain.entities.merchant_entities import MerchantLink
    from app.domain.entities.auth_entities import User

    org, merchant, _, _ = await _seed(engine, f"m-{uuid4().hex[:20]}@example.test")
    _, customer, _, _ = await _seed(engine, f"c-{uuid4().hex[:20]}@example.test")
    link, employee = uuid4(), uuid4()
    async with async_sessionmaker(engine, expire_on_commit=False).begin() as db:
        db.add(User(id=employee, email=f"e-{uuid4().hex[:16]}@example.test",
                    organization_id=org, role="employee", full_name="employee"))
        db.add(MerchantLink(id=link, merchant_org_id=org, party_kind="customer",
                            party_id=uuid4(), external_user_id=customer, status="accepted"))
    shop, staff, phone, old_phone = uuid4(), uuid4(), uuid4(), uuid4()
    key = X25519PrivateKey.generate()
    async with engine.begin() as conn:
        await peer.install(conn)
        await peer.register(conn, user=merchant, device=shop)
        await peer.register(conn, user=employee, device=staff,
                            public_key=b64(raw_public(X25519PrivateKey.generate())))
        await peer.register(conn, user=customer, device=phone, public_key=b64(raw_public(key)))
        await peer.register(conn, user=customer, device=old_phone)  # older build: no key
        with pytest.raises(ValueError):
            await peer.register(conn, user=customer, device=phone, public_key="bm90LWEta2V5")
        with pytest.raises(peer.PeerDenied):
            await peer.recipient_keys(conn, user=customer, device=phone, link_id=link)
        with pytest.raises(peer.PeerDenied):
            await peer.recipient_keys(conn, user=merchant, device=phone, link_id=link)
        found = await peer.recipient_keys(conn, user=merchant, device=shop, link_id=link)
        assert [f["device_id"] for f in found] == [str(phone)]

        for readable in ({"debts": [{"currency": "SAR", "remaining_minor": 5}]},
                         base64.b64encode(b'{"debts":[]}').decode(),
                         {"v": 1, "alg": "none", "n": "", "c": "", "k": {}}):
            with pytest.raises(ValueError):
                await peer.push(conn, user=merchant, device=shop, link_id=link,
                                kind="debt_snapshot", op_id=uuid4(), payload=readable)
        # Sealed also for the employee's device: the relay still drops it.
        op = uuid4()
        staff_key = (await conn.execute(text(
            "SELECT public_key FROM business_peer_devices WHERE device_id = :d"), {"d": staff})).scalar()
        envelope = seal(b"{}", {str(phone): raw_public(key),
                                str(staff): base64.b64decode(staff_key)}, str(link), str(op))
        await peer.push(conn, user=merchant, device=shop, link_id=link,
                        kind="debt_snapshot", op_id=op, payload=envelope)
        destinations = await conn.scalar(text(
            "SELECT destinations FROM business_peer_transit WHERE id = :i"), {"i": op})
        assert destinations == [str(phone)]
        assert await peer.pull(conn, user=employee, device=staff) == []
        assert await peer.pull(conn, user=customer, device=old_phone) == []

        # Never delivered: gone after the 90-day retention.
        later = datetime.now(timezone.utc) + peer.RETENTION + timedelta(minutes=1)
        assert await peer.purge_expired(conn, now=later) >= 1
        assert await conn.scalar(text(
            "SELECT COUNT(*) FROM business_peer_transit WHERE id = :i"), {"i": op}) == 0


@pytest.mark.asyncio
async def test_an_active_employee_publishes_the_debts_of_a_customer_he_linked(engine):
    """Owner 07-12h: an employee (his own personal account, a branch member of
    the merchant) linked a customer — his phone fetches the customer's keys
    and publishes the sealed copy; the customer is notified. A former
    employee cannot, and employees still never join the conversation."""
    from sqlalchemy.ext.asyncio import async_sessionmaker
    from app.domain.entities.branch_entities import BranchMember
    from app.domain.entities.merchant_entities import MerchantLink

    org, merchant, branch, _ = await _seed(engine, f"m-{uuid4().hex[:20]}@example.test")
    _, customer, _, _ = await _seed(engine, f"c-{uuid4().hex[:20]}@example.test")
    _, worker, _, _ = await _seed(engine, f"w-{uuid4().hex[:20]}@example.test")
    _, former, _, _ = await _seed(engine, f"f-{uuid4().hex[:20]}@example.test")
    link = uuid4()
    async with async_sessionmaker(engine, expire_on_commit=False).begin() as db:
        db.add(MerchantLink(id=link, merchant_org_id=org, party_kind="customer",
                            party_id=uuid4(), external_user_id=customer, status="accepted"))
        db.add(BranchMember(organization_id=org, user_id=worker, branch_ids=f'["{branch}"]'))
        db.add(BranchMember(organization_id=org, user_id=former, status="removed",
                            branch_ids=f'["{branch}"]'))
    staff, gone, phone = uuid4(), uuid4(), uuid4()
    key = X25519PrivateKey.generate()
    async with engine.begin() as conn:
        await peer.install(conn)
        await peer.register(conn, user=worker, device=staff)
        await peer.register(conn, user=former, device=gone)
        await peer.register(conn, user=customer, device=phone, public_key=b64(raw_public(key)))
        found = await peer.recipient_keys(conn, user=worker, device=staff, link_id=link)
        assert [f["device_id"] for f in found] == [str(phone)]
        op = uuid4()
        envelope = seal(b"{}", {str(phone): raw_public(key)}, str(link), str(op))
        sent = await peer.push(conn, user=worker, device=staff, link_id=link,
                               kind="debt_snapshot", op_id=op, payload=envelope)
        assert sent["recipients"] == [str(customer)]
        assert [i["id"] for i in await peer.pull(conn, user=customer, device=phone)] == [str(op)]
        with pytest.raises(peer.PeerDenied):
            await peer.recipient_keys(conn, user=former, device=gone, link_id=link)
        with pytest.raises(peer.PeerDenied):
            await peer.push(conn, user=former, device=gone, link_id=link, kind="debt_snapshot",
                            op_id=uuid4(), payload=seal(b"{}", {str(phone): raw_public(key)},
                                                        str(link), str(uuid4())))
        with pytest.raises(peer.PeerDenied):
            await peer.push(conn, user=worker, device=staff, link_id=link,
                            kind="chat", op_id=uuid4(), payload={"text": "x"})
