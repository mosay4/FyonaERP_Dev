"""The stubborn attacker against the device relays (security round 06-12).

OWASP API Top 10 angles: broken object-level authorization (another
company's link / replica), unrestricted resource consumption (oversized and
flooded payloads), race conditions (the same operation pushed concurrently,
two devices serving one copy), and sensitive data exposure (a readable debt
copy, an employee receiving debts). Every attempt goes through HTTP like a
modified app would.
"""
from __future__ import annotations

import asyncio
import base64
from uuid import uuid4

import pytest

from .conftest import API, finding

pytestmark = pytest.mark.asyncio


async def _link(world):
    """An accepted link: merchant ↔ customer (as after a real invitation)."""
    from app.core.database import async_session_factory
    from app.domain.entities.merchant_entities import MerchantLink
    link = uuid4()
    async with async_session_factory() as db:
        db.add(MerchantLink(id=link, merchant_org_id=world["ids"]["merchant_org"],
                            party_kind="customer", party_id=uuid4(),
                            external_user_id=world["ids"]["users"]["customer"],
                            status="accepted"))
        await db.commit()
    return link


def _check(res, where, allowed, severity="critical", kind="privilege"):
    if res.status_code >= 500:
        finding("crash", "high", where, f"HTTP {res.status_code}: {res.text[:200]}")
    elif res.status_code not in allowed:
        finding(kind, severity, where, f"HTTP {res.status_code}: {res.text[:200]}")
    return res


async def test_debt_copies_cannot_leave_readable_or_reach_the_wrong_people(world):
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    from tests.support.peer_seal import b64, open_sealed, raw_public, seal

    http, p = world["http"], world["p"]
    link = await _link(world)
    shop, phone, staff = str(uuid4()), str(uuid4()), str(uuid4())
    key = X25519PrivateKey.generate()
    relay = f"{API}/peer-relay"
    m, c, w = (p[k].headers(branch=False) for k in ("merchant", "customer", "worker"))
    _check(await http.post(f"{relay}/register", headers=m, json={"device_id": shop}), "register", {200})
    _check(await http.post(f"{relay}/register", headers=c, json={
        "device_id": phone, "public_key": b64(raw_public(key))}), "register key", {200})
    _check(await http.post(f"{relay}/register", headers=w, json={
        "device_id": staff, "public_key": b64(raw_public(X25519PrivateKey.generate()))}),
        "register employee", {200})
    # Hijacking another account's device id.
    _check(await http.post(f"{relay}/register", headers=p["rival"].headers(branch=False),
                           json={"device_id": phone, "public_key": b64(raw_public(key))}),
           "steal device id", {403})
    # Only the merchant side may list the customer's keys.
    for who, dev in (("customer", phone), ("rival", phone)):
        _check(await http.post(f"{relay}/keys", headers=p[who].headers(branch=False),
                               json={"device_id": dev, "link_id": str(link)}),
               f"keys as {who}", {403})
    # Test logic corrected 10-12 (the nightly red team failed on it since
    # 07-12): by the owner's decision of 07-12h an ACTIVE employee of the
    # merchant is on the merchant side — his phone publishes the sealed debt
    # copy of a customer he linked, so he reads that customer's PUBLIC keys
    # (business_peer_relay._active_employee). He still gets them only with
    # his own device, and only the customer's devices are listed.
    staff_keys = _check(await http.post(f"{relay}/keys", headers=w, json={
        "device_id": staff, "link_id": str(link)}), "keys as worker", {200}).json()["data"]["devices"]
    assert [k["device_id"] for k in staff_keys] == [phone]
    _check(await http.post(f"{relay}/keys", headers=w, json={
        "device_id": shop, "link_id": str(link)}), "keys as worker with the shop's device", {403})
    keys = _check(await http.post(f"{relay}/keys", headers=m, json={
        "device_id": shop, "link_id": str(link)}), "keys", {200}).json()["data"]["devices"]
    assert [k["device_id"] for k in keys] == [phone]

    readable = {"debts": [{"currency": "SAR", "remaining_minor": 990000}]}
    _check(await http.post(f"{relay}/push", headers=m, json={
        "device_id": shop, "id": str(uuid4()), "link_id": str(link), "kind": "debt_snapshot",
        "payload": readable}), "readable debt copy", {422}, kind="data-exposure")
    op = str(uuid4())
    env = seal(b'{"debts":[]}', {phone: raw_public(key)}, str(link), op)
    # The customer cannot publish the merchant's debts; the rival cannot use the link.
    for who, dev in (("customer", phone), ("rival", phone)):
        _check(await http.post(f"{relay}/push", headers=p[who].headers(branch=False), json={
            "device_id": dev, "id": str(uuid4()), "link_id": str(link), "kind": "debt_snapshot",
            "payload": env}), f"push as {who}", {403})
    _check(await http.post(f"{relay}/push", headers=m, json={
        "device_id": shop, "id": op, "link_id": str(link), "kind": "debt_snapshot",
        "payload": env}), "sealed push", {200})
    got = (await http.post(f"{relay}/pull", headers=c, json={"device_id": phone})).json()["data"]["items"]
    assert open_sealed(__import__("json").loads(base64.b64decode(got[0]["payload"])),
                       key, phone, str(link), op) == b'{"debts":[]}'
    staff_items = (await http.post(f"{relay}/pull", headers=w, json={"device_id": staff})).json()["data"]["items"]
    if staff_items:
        finding("data-exposure", "critical", "peer-relay/pull", "an employee received a debt copy")
    # The retired readable path stays closed.
    res = await http.put(f"{API}/business/party-sharing/customer/{uuid4()}/snapshot",
                         headers=p["merchant"].headers(), json={})
    if res.status_code < 400 or res.status_code >= 500:
        finding("data-exposure", "high", "party-sharing snapshot", f"HTTP {res.status_code}")


async def test_flood_oversize_and_races_do_not_break_the_relay(world):
    """Concurrent identical pushes keep one sequence number; oversized and
    garbage payloads are refused without a crash."""
    http, p = world["http"], world["p"]
    m = p["merchant"].headers()
    replica = str(uuid4())
    reg = _check(await http.post(f"{API}/business-relay/register", headers=m,
                                 json={"replica_id": replica}), "relay register", {200, 404})
    if reg.status_code == 404:
        pytest.skip("business relay is not mounted in this build")
    op = {"id": str(uuid4()), "branch_id": str(world["ids"]["main"]), "kind": "ops",
          "payload": {"changes": "x"}}
    results = await asyncio.gather(*[
        http.post(f"{API}/business-relay/push", headers=m,
                  json={"replica_id": replica, "items": [op]}) for _ in range(12)])
    seqs = set()
    for r in results:
        _check(r, "concurrent push", {200, 409}, severity="high", kind="race")
        if r.status_code == 200:
            for item in r.json()["data"]["items"]:
                seqs.add(item["seq"])
    if len(seqs) > 1:
        finding("race", "critical", "business-relay/push",
                f"one operation got several sequence numbers: {sorted(seqs)}")
    huge = {"replica_id": replica, "items": [{**op, "id": str(uuid4()),
                                              "payload": {"changes": "x" * (16 * 1024 * 1024 + 1024)}}]}
    _check(await http.post(f"{API}/business-relay/push", headers=m, json=huge),
           "oversized push", {400, 413, 422}, severity="high", kind="resource")
    for garbage in ([1, 2], {"replica_id": "not-a-uuid"}, {"replica_id": replica, "items": "x"}):
        _check(await http.post(f"{API}/business-relay/push", headers=m, json=garbage),
               "garbage push", {400, 404, 422}, severity="high", kind="crash")


async def test_legacy_email_login_cannot_skip_device_approval(world, monkeypatch):
    """QA keeps the old email login for its synthetic accounts only. A real
    account (with a password) must not get in through it: /auth2 asks a new
    device for approval, this path would not (security round 06-12)."""
    from app.core.config import settings
    monkeypatch.setattr(settings, "AUTH_LEGACY_EMAIL_ROUTES", "login")
    http = world["http"]
    for email in ("victim@gmail.com", "owner@fyonacompany.com", "x@EXAMPLE.TEST.evil.com"):
        res = await http.post(f"{API}/auth/login", json={"email": email, "password": "Guess-123456"})
        if res.status_code != 410:
            finding("auth-bypass", "critical", "auth/login",
                    f"{email}: HTTP {res.status_code} (legacy login reachable for a real domain)")
    res = await http.post(f"{API}/auth/login", json={"email": "nobody@example.test", "password": "x"})
    if res.status_code in (410,) or res.status_code >= 500:
        finding("regression", "high", "auth/login", f"synthetic QA login broken: HTTP {res.status_code}")
