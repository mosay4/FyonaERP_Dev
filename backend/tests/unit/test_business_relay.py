"""The relay sequences and carries device operations, then forgets them."""

from datetime import datetime, timedelta, timezone
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text

from app.domain.services import business_relay as relay
from tests.unit.test_qa_business_ledger import engine, _seed  # noqa: F401


async def _ready(engine):
    async with engine.begin() as conn:
        await relay.install(conn)


def _op(branch, body="x"):
    return {"id": str(uuid4()), "branch_id": str(branch), "kind": "ops",
            "payload": {"changes": body}}


async def _org_ops(conn, org):
    return (await conn.execute(text(
        "SELECT COUNT(*) FROM business_relay_ops WHERE organization_id = :o"
    ), {"o": org})).scalar()


async def _org_inbox(conn, org):
    return (await conn.execute(text(
        "SELECT COUNT(*) FROM business_relay_inbox i JOIN business_relay_replicas r "
        "ON r.id = i.replica_id WHERE r.organization_id = :o"
    ), {"o": org})).scalar()


async def _count(conn, table):
    return (await conn.execute(text(f"SELECT COUNT(*) FROM {table}"))).scalar()


@pytest.mark.asyncio
async def test_operations_are_sequenced_carried_and_then_deleted(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    a, b, c = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        first = await relay.register(conn, org=org, user=owner, session=None, replica_id=a)
        # The first replica of the organization holds the only copy.
        assert first["resync_required"] is False
        second = await relay.register(conn, org=org, user=owner, session=None, replica_id=b)
        third = await relay.register(conn, org=org, user=owner, session=None, replica_id=c)
        # Later replicas need a copy from a live device: the server has none.
        assert second["resync_required"] and third["resync_required"]

        x, y = _op(branch, "x"), _op(branch, "y")
        pushed = await relay.push(conn, org=org, user=owner, replica_id=a, items=[x])
        pushed += await relay.push(conn, org=org, user=owner, replica_id=b, items=[y])
        assert [p["seq"] for p in pushed] == [1, 2]
        # A retry keeps the original arrival order.
        again = await relay.push(conn, org=org, user=owner, replica_id=a, items=[x])
        assert again == [pushed[0]]

        for_c = await relay.pull(conn, org=org, user=owner, replica_id=c)
        assert [i["seq"] for i in for_c["items"]] == [1, 2] and for_c["drained"]
        for_a = await relay.pull(conn, org=org, user=owner, replica_id=a)
        # The author never receives its own operation back.
        assert [i["seq"] for i in for_a["items"]] == [2]

        await relay.ack(conn, org=org, user=owner, replica_id=c,
                        op_ids=[UUID(x["id"]), UUID(y["id"])])
        assert await _org_ops(conn, org) == 2
        await relay.ack(conn, org=org, user=owner, replica_id=b, op_ids=[UUID(x["id"])])
        await relay.ack(conn, org=org, user=owner, replica_id=a, op_ids=[UUID(y["id"])])
        # Every destination stored them: nothing Business is left.
        assert await _org_ops(conn, org) == 0
        assert await _org_inbox(conn, org) == 0
        # A very late retry of a delivered push is still not re-sequenced.
        late = await relay.push(conn, org=org, user=owner, replica_id=a, items=[x])
        assert late == [pushed[0]]


@pytest.mark.asyncio
async def test_expired_operations_are_dropped_and_the_absent_device_resyncs(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    a, b = uuid4(), uuid4()
    old = datetime.now(timezone.utc) - timedelta(days=91)
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=a)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=b)
        await relay.snapshot_applied(conn, org=org, user=owner, replica_id=b)
        await relay.push(conn, org=org, user=owner, replica_id=a,
                         items=[_op(branch)], now=old)
        assert await relay.purge_expired(conn) == 1
        assert await _org_ops(conn, org) == 0
        away = await relay.pull(conn, org=org, user=owner, replica_id=b)
        assert away["items"] == [] and away["resync_required"] is True


@pytest.mark.asyncio
async def test_snapshot_hand_over_reaches_only_the_waiting_device(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    live, fresh = uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=live)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=fresh)
        asked = await relay.request_snapshot(conn, org=org, user=owner, replica_id=fresh)
        assert asked["requested"]
        request = (await relay.pull(conn, org=org, user=owner, replica_id=live))["items"]
        assert [i["kind"] for i in request] == ["snapshot_request"]
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=live,
                                          target=fresh, payload={"rows": []})
        # A second answer is not needed.
        assert not await relay.serve_snapshot(conn, org=org, user=owner, replica_id=live,
                                              target=fresh, payload={"rows": []})
        got = (await relay.pull(conn, org=org, user=owner, replica_id=fresh))["items"]
        assert [i["kind"] for i in got] == ["snapshot"]


@pytest.mark.asyncio
async def test_strangers_cannot_use_another_organization_replica(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    other_org, stranger, _, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    mine = uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=mine)
        with pytest.raises(relay.RelayAccessDenied):
            await relay.pull(conn, org=other_org, user=stranger, replica_id=mine)
        with pytest.raises(relay.RelayAccessDenied):
            await relay.register(conn, org=other_org, user=stranger, session=None,
                                 replica_id=mine)


@pytest.mark.asyncio
async def test_a_retired_device_no_longer_holds_anything_back(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    a, gone = uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=a)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=gone)
        await relay.push(conn, org=org, user=owner, replica_id=a, items=[_op(branch)])
        assert await _org_ops(conn, org) == 1
        await relay.retire(conn, org=org, user=owner, replica_id=gone)
        # It only waited for the retired device: deleted.
        assert await _org_ops(conn, org) == 0
        # A device that is alone again holds the only copy: no resync.
        fresh = await relay.request_snapshot(conn, org=org, user=owner, replica_id=a)
        assert fresh["requested"] is False
        with pytest.raises(relay.RelayAccessDenied):
            await relay.pull(conn, org=org, user=owner, replica_id=gone)
        mine = await relay.my_replicas(conn, org=org, user=owner)
        assert [r["replica_id"] for r in mine] == [str(a)]


@pytest.mark.asyncio
async def test_a_retired_device_that_returns_rejoins_with_a_full_copy(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    a, back = uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=a)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=back)
        await relay.snapshot_applied(conn, org=org, user=owner, replica_id=back)
        await relay.retire(conn, org=org, user=owner, replica_id=back)
        again = await relay.register(conn, org=org, user=owner, session=None, replica_id=back)
        assert again["resync_required"] is True
        assert (await relay.pull(conn, org=org, user=owner, replica_id=back))["resync_required"]


@pytest.mark.asyncio
async def test_a_reset_account_drops_what_is_on_its_way_and_tells_every_other_device(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-reset-{uuid4().hex[:14]}@example.test")
    await _ready(engine)
    a, b, c = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        for rid in (a, b, c):
            await relay.register(conn, org=org, user=owner, session=None, replica_id=rid)
        await relay.push(conn, org=org, user=owner, replica_id=b, items=[_op(branch, "old")])
        assert await _org_ops(conn, org) == 1
        # Device a resets the account.
        told = await relay.reset_organization(conn, org=org, user=owner, replica_id=a)
        assert told == 2
        for rid in (b, c):
            got = await relay.pull(conn, org=org, user=owner, replica_id=rid)
            # Only the reset reaches them; the old operation is gone.
            assert [i["kind"] for i in got["items"]] == ["reset"]
            assert got["resync_required"] is False
        mine = await relay.pull(conn, org=org, user=owner, replica_id=a)
        assert mine["items"] == []
        # Each device acknowledges it; then nothing of it is kept.
        for rid in (b, c):
            got = await relay.pull(conn, org=org, user=owner, replica_id=rid)
            await relay.ack(conn, org=org, user=owner, replica_id=rid, op_ids=[UUID(got["items"][0]["id"])])
        assert await _org_ops(conn, org) == 0 and await _org_inbox(conn, org) == 0


@pytest.mark.asyncio
async def test_only_the_owner_side_or_the_same_user_serves_a_full_copy(engine):
    """Security round 06-12: an employee's copy (their branches only, perhaps
    from a modified app) never becomes another account's data. The owner side
    serves employees; an employee may serve only their own other device."""
    import json
    from sqlalchemy.ext.asyncio import async_sessionmaker
    from app.domain.entities.branch_entities import BranchMember

    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    _, worker, _, _ = await _seed(engine, f"relay-w-{uuid4().hex[:18]}@example.test")
    async with async_sessionmaker(engine, expire_on_commit=False).begin() as db:
        db.add(BranchMember(organization_id=org, user_id=worker, status="active",
                            all_branches=False, branch_ids=json.dumps([str(branch)])))
    await _ready(engine)
    shop, staff, staff2, owner_new = uuid4(), uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=shop)
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff)
        await relay.snapshot_applied(conn, org=org, user=worker, replica_id=staff)
        # The owner's new phone: only the owner's devices are asked.
        await relay.register(conn, org=org, user=owner, session=None, replica_id=owner_new)
        await relay.request_snapshot(conn, org=org, user=owner, replica_id=owner_new)
        asked = (await relay.pull(conn, org=org, user=worker, replica_id=staff))["items"]
        assert "snapshot_request" not in [i["kind"] for i in asked]
        with pytest.raises(relay.RelayAccessDenied):
            await relay.serve_snapshot(conn, org=org, user=worker, replica_id=staff,
                                       target=owner_new, payload={"rows": ["forged"]})
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=shop,
                                          target=owner_new, payload={"rows": []})
        # The employee's second phone: the owner and the employee's own phone may serve.
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff2)
        await relay.request_snapshot(conn, org=org, user=worker, replica_id=staff2)
        kinds = [i["kind"] for i in (await relay.pull(conn, org=org, user=worker,
                                                      replica_id=staff))["items"]]
        assert "snapshot_request" in kinds
        assert await relay.serve_snapshot(conn, org=org, user=worker, replica_id=staff,
                                          target=staff2, payload={"rows": []})


async def _staffed(engine, branches):
    """An organization with one employee limited to ``branches``."""
    import json
    from sqlalchemy.ext.asyncio import async_sessionmaker
    from app.domain.entities.branch_entities import BranchMember

    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    _, worker, _, _ = await _seed(engine, f"relay-w-{uuid4().hex[:18]}@example.test")
    async with async_sessionmaker(engine, expire_on_commit=False).begin() as db:
        db.add(BranchMember(organization_id=org, user_id=worker, status="active",
                            all_branches=False,
                            branch_ids=json.dumps([str(b) for b in branches(branch)])))
    await _ready(engine)
    return org, owner, worker, branch


async def _allow(engine, org, worker, branches):
    import json
    async with engine.begin() as conn:
        await conn.execute(text(
            "UPDATE branch_members SET branch_ids = :b WHERE organization_id = :o AND user_id = :u"),
            {"b": json.dumps([str(b) for b in branches]), "o": org, "u": worker})


@pytest.mark.asyncio
async def test_a_branch_given_back_delivers_what_was_recorded_meanwhile(engine):
    """Owner 09-12: stock 974 on the merchant's phone and 980 on the
    employee's. The branch was taken from the employee and given back; the
    four sales made in between never reached their phone."""
    other = uuid4()
    org, owner, worker, branch = await _staffed(engine, lambda b: [other])
    shop, old_shop, staff = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=shop)
        # The owner's other phone, switched off: the server keeps what it waits for.
        await relay.register(conn, org=org, user=owner, session=None, replica_id=old_shop)
        await relay.snapshot_applied(conn, org=org, user=owner, replica_id=old_shop)
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff)
        await relay.snapshot_applied(conn, org=org, user=worker, replica_id=staff)
        sales = [_op(branch, f"sale-{n}") for n in range(4)]
        await relay.push(conn, org=org, user=owner, replica_id=shop, items=sales)
        assert (await relay.pull(conn, org=org, user=worker, replica_id=staff))["items"] == []
    await _allow(engine, org, worker, [other, branch])
    async with engine.begin() as conn:
        done = await relay.branches_granted(conn, org=org, user=worker,
                                            branches={str(branch)})
        assert done["queued"] == 4
        got = (await relay.pull(conn, org=org, user=worker, replica_id=staff))["items"]
        assert [i["id"] for i in got] == [s["id"] for s in sales]
        assert [i["seq"] for i in got] == sorted(i["seq"] for i in got)
        # Asked twice (the owner saved the employee again): nothing is doubled.
        again = await relay.branches_granted(conn, org=org, user=worker,
                                             branches={str(branch)})
        assert again["queued"] == 0
        # The employee's own operations are not sent back to the phone that made them.
        mine = _op(branch, "mine")
        await relay.push(conn, org=org, user=worker, replica_id=staff, items=[mine])
        await relay.branches_granted(conn, org=org, user=worker, branches=None)
        ids = [i["id"] for i in (await relay.pull(conn, org=org, user=worker,
                                                  replica_id=staff))["items"]]
        assert mine["id"] not in ids


@pytest.mark.asyncio
async def test_a_branch_given_back_takes_a_full_copy_only_from_a_complete_device(engine):
    other = uuid4()
    org, owner, worker, branch = await _staffed(engine, lambda b: [other])
    shop, staff = uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=shop)
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff)
        await relay.snapshot_applied(conn, org=org, user=worker, replica_id=staff)
        # The owner's phone is complete and alive: what the server no longer
        # holds comes from it.
        done = await relay.branches_granted(conn, org=org, user=worker,
                                            branches={str(branch)})
        assert done["resync"] is True
        assert (await relay.pull(conn, org=org, user=worker,
                                 replica_id=staff))["resync_required"] is True
        await relay.snapshot_applied(conn, org=org, user=worker, replica_id=staff)
        # The owner's phone itself waits for a copy (reinstalled): it is not
        # a source, and the employee's data is left as it is.
        await conn.execute(text(
            "UPDATE business_relay_replicas SET resync_required = true WHERE id = :r"),
            {"r": shop})
        done = await relay.branches_granted(conn, org=org, user=worker,
                                            branches={str(branch)})
        assert done["resync"] is False
        assert (await relay.pull(conn, org=org, user=worker,
                                 replica_id=staff))["resync_required"] is False


@pytest.mark.asyncio
async def test_an_incomplete_device_never_serves_and_a_request_is_not_repeated(engine):
    org, owner, branch, _ = await _seed(engine, f"relay-{uuid4().hex[:20]}@example.test")
    await _ready(engine)
    first, second, third = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=first)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=second)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=third)
        for _ in range(5):
            await relay.request_snapshot(conn, org=org, user=owner, replica_id=third)
        asked = [i for i in (await relay.pull(conn, org=org, user=owner,
                                              replica_id=first))["items"]
                 if i["kind"] == "snapshot_request"]
        assert len(asked) == 1
        # «second» still waits for its own copy.
        assert not await relay.serve_snapshot(conn, org=org, user=owner, replica_id=second,
                                              target=third, payload={"rows": ["partial"]})
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=first,
                                          target=third, payload={"rows": []})


@pytest.mark.asyncio
async def test_what_the_serving_device_has_not_received_follows_its_copy(engine):
    """Owner 09-12 (root cause of an operation that never reached a newly
    joined device): an operation sequenced BEFORE the new device registered
    waits only for the devices that existed then. If the serving device hands
    over its copy before receiving it, the new device would never get it."""
    org, owner, worker, branch = await _staffed(engine, lambda b: [b])
    main, late, fresh = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=main)
        await relay.register(conn, org=org, user=worker, session=None, replica_id=late)
        await relay.snapshot_applied(conn, org=org, user=worker, replica_id=late)
        # The employee records an operation; the owner's phone has not pulled it.
        missed = _op(branch)
        await relay.push(conn, org=org, user=worker, replica_id=late, items=[missed])
        # Only now a second owner device appears and asks for the full copy.
        await relay.register(conn, org=org, user=owner, session=None, replica_id=fresh)
        await relay.request_snapshot(conn, org=org, user=owner, replica_id=fresh)
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=main,
                                          target=fresh, payload={"rows": []})
        got = (await relay.pull(conn, org=org, user=owner, replica_id=fresh))["items"]
        assert [i["kind"] for i in got] == ["snapshot", "ops"]
        assert got[1]["id"] == missed["id"]
        # Served twice / asked again: still once.
        await relay.ack(conn, org=org, user=owner, replica_id=fresh,
                        op_ids=[UUID(i["id"]) for i in got])
        assert (await relay.pull(conn, org=org, user=owner, replica_id=fresh))["items"] == []
        # The serving device still receives it itself.
        assert [i["id"] for i in (await relay.pull(conn, org=org, user=owner,
                replica_id=main))["items"] if i["kind"] == "ops"] == [missed["id"]]


@pytest.mark.asyncio
async def test_removed_installs_never_block_a_new_device_for_ever(engine):
    """Owner 09-12: the merchant reinstalled the app; the earlier installs
    never come back. The new install waits for a copy nobody will send — and
    (being «incomplete») could not give its own copy to an employee's new
    phone either. With no complete live device, the best live copy serves."""
    org, owner, worker, branch = await _staffed(engine, lambda b: [b])
    gone, phone, staff = uuid4(), uuid4(), uuid4()
    long_ago = datetime.now(timezone.utc) - timedelta(days=5)
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=gone,
                             now=long_ago)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=phone)
        assert (await relay.request_snapshot(conn, org=org, user=owner,
                                             replica_id=phone))["resync_required"]
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff)
        await relay.request_snapshot(conn, org=org, user=worker, replica_id=staff)
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=phone,
                                          target=staff, payload={"rows": []})


@pytest.mark.asyncio
async def test_an_incomplete_device_still_never_serves_while_a_complete_one_lives(engine):
    org, owner, worker, branch = await _staffed(engine, lambda b: [b])
    whole, partial, staff = uuid4(), uuid4(), uuid4()
    async with engine.begin() as conn:
        await relay.register(conn, org=org, user=owner, session=None, replica_id=whole)
        await relay.register(conn, org=org, user=owner, session=None, replica_id=partial)
        await relay.register(conn, org=org, user=worker, session=None, replica_id=staff)
        await relay.request_snapshot(conn, org=org, user=worker, replica_id=staff)
        assert not await relay.serve_snapshot(conn, org=org, user=owner, replica_id=partial,
                                              target=staff, payload={"rows": ["partial"]})
        assert await relay.serve_snapshot(conn, org=org, user=owner, replica_id=whole,
                                          target=staff, payload={"rows": []})
