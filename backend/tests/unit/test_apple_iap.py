"""Apple In-App Purchase (StoreKit 2) on the server.

A test CA stands in for Apple Root CA - G3 (same chain shape and marker OIDs),
so every rule runs exactly like production: chain, signature, bundle, the
account binding, idempotency, renewal, refund, and Premium never stacking.
"""
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import jwt
import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
from sqlalchemy import select

from app.domain.entities.apple_iap_entities import AppleIapTransaction
from app.domain.entities.auth_entities import Organization, User
from app.domain.entities.subscription_invoice_entities import SubscriptionInvoice
from app.domain.services import apple_iap, section_entitlements as ent

from tests.unit.auth2_support import PASSWORD, PHONE, PHONE2, DeviceKey, auth_headers, env, proof  # noqa: F401

NOW = datetime.now(timezone.utc)


def _cert(name, key, issuer_name, issuer_key, *, ca, oid=None, days=3650):
    b = (x509.CertificateBuilder()
         .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)]))
         .issuer_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, issuer_name)]))
         .public_key(key.public_key()).serial_number(x509.random_serial_number())
         .not_valid_before(NOW - timedelta(days=1)).not_valid_after(NOW + timedelta(days=days))
         .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True))
    if oid:
        b = b.add_extension(x509.UnrecognizedExtension(x509.ObjectIdentifier(oid), b"\x05\x00"), critical=False)
    return b.sign(issuer_key, hashes.SHA256())


class FakeApple:
    def __init__(self):
        self.root_key = ec.generate_private_key(ec.SECP256R1())
        self.root = _cert("Test Root G3", self.root_key, "Test Root G3", self.root_key, ca=True)
        self.inter_key = ec.generate_private_key(ec.SECP256R1())
        self.inter = _cert("Test WWDR", self.inter_key, "Test Root G3", self.root_key, ca=True,
                           oid="1.2.840.113635.100.6.2.1")
        self.leaf_key = ec.generate_private_key(ec.SECP256R1())
        self.leaf = _cert("Test StoreKit", self.leaf_key, "Test WWDR", self.inter_key, ca=False,
                          oid="1.2.840.113635.100.6.11.1")

    def sign(self, payload: dict, *, leaf_key=None, chain=None) -> str:
        import base64
        der = [c.public_bytes(serialization.Encoding.DER) for c in (chain or (self.leaf, self.inter, self.root))]
        return jwt.encode(payload, leaf_key or self.leaf_key, algorithm="ES256",
                          headers={"x5c": [base64.b64encode(d).decode() for d in der]})

    def tx(self, *, user_id=None, product="fyona.business.yearly", tid=None, oid=None,
           days=365, start=None, revoked=False, env="Sandbox", bundle="com.fyona.erp.fyonaFlutter", **extra):
        start = start or NOW
        tid = tid or str(uuid4().int)[:16]
        p = {
            "transactionId": tid, "originalTransactionId": oid or tid, "bundleId": bundle,
            "productId": product, "type": "Auto-Renewable Subscription",
            "purchaseDate": int(start.timestamp() * 1000),
            "expiresDate": int((start + timedelta(days=days)).timestamp() * 1000),
            "environment": env, "price": 99990, "currency": "SAR", "storefront": "SAU",
        }
        if user_id:
            p["appAccountToken"] = str(user_id)
        if revoked:
            p["revocationDate"] = int(NOW.timestamp() * 1000)
        p.update(extra)
        return self.sign(p)


@pytest.fixture()
def apple(monkeypatch):
    fake = FakeApple()
    monkeypatch.setattr(apple_iap, "_root_cert", lambda: fake.root)
    return fake


async def _account(env, phone=PHONE):
    dev = DeviceKey()
    r = await env.client.post("/auth2/register", json={
        "full_name": "مشترك", "phone_e164": phone, "password": PASSWORD,
        "device": dev.payload(), **(await proof(env, dev, "register"))})
    assert r.status_code == 200, r.text
    headers = auth_headers(r.json(), dev)
    async with env.factory() as db:
        user = (await db.execute(select(User).where(User.phone_e164 == phone))).scalar_one()
    return user, headers


async def _org(env, user):
    async with env.factory() as db:
        return await db.get(Organization, user.organization_id)


def test_chain_and_signature_rules(apple):
    good = apple.tx()
    assert apple_iap.verify_jws(good)["productId"] == "fyona.business.yearly"
    other = FakeApple()  # a forger's own CA with the same shape
    with pytest.raises(apple_iap.AppleIapError) as e:
        apple_iap.verify_jws(other.tx())
    assert e.value.code == "untrusted_root"
    # Apple's chain but signed by someone else's key.
    forged = apple.sign({"productId": "x"}, leaf_key=ec.generate_private_key(ec.SECP256R1()))
    with pytest.raises(apple_iap.AppleIapError) as e:
        apple_iap.verify_jws(forged)
    assert e.value.code == "bad_signature"
    # Leaf without Apple's marker OID.
    bare = _cert("x", apple.leaf_key, "Test WWDR", apple.inter_key, ca=False)
    with pytest.raises(apple_iap.AppleIapError) as e:
        apple_iap.verify_jws(apple.sign({"a": 1}, chain=(bare, apple.inter, apple.root)))
    assert e.value.code == "not_apple_cert"
    with pytest.raises(apple_iap.AppleIapError):
        apple_iap.verify_jws("not.a.jws")


def test_pinned_apple_root_is_real_g3():
    cert = apple_iap._root_cert()
    assert "Apple Root CA - G3" in cert.subject.rfc4514_string()


async def test_purchase_activates_business_with_apple_dates_and_invoice(env, apple):
    user, headers = await _account(env)
    token = apple.tx(user_id=user.id, tid="1000000001")
    r = await env.client.post("/payments/apple/transactions", json={"signed_transaction": token},
                              headers=headers)
    assert r.status_code == 200, r.text
    body = r.json()["data"]
    assert body["plan"] == "business" and body["status"] == "active"
    org = await _org(env, user)
    active = ent.active_subscriptions(org)
    assert set(active) == {"business"}
    async with env.factory() as db:
        inv = (await db.execute(select(SubscriptionInvoice).where(
            SubscriptionInvoice.provider_payment_id == "apple:1000000001"))).scalar_one()
        assert inv.payment_method == "apple" and float(inv.amount) == pytest.approx(99.99) and inv.currency == "SAR"
    # Same transaction again (retry / restore): no second activation or invoice.
    end_before = active["business"]["end_date"]
    r = await env.client.post("/payments/apple/transactions",
                              json={"signed_transaction": token, "source": "restore"}, headers=headers)
    assert r.status_code == 200
    org = await _org(env, user)
    assert ent.active_subscriptions(org)["business"]["end_date"] == end_before
    async with env.factory() as db:
        n = len((await db.execute(select(SubscriptionInvoice).where(
            SubscriptionInvoice.provider_payment_id == "apple:1000000001"))).scalars().all())
    assert n == 1


async def test_one_apple_purchase_never_unlocks_two_accounts(env, apple):
    owner, h1 = await _account(env, PHONE)
    other, h2 = await _account(env, PHONE2)
    first = apple.tx(user_id=owner.id, tid="2000000001")
    assert (await env.client.post("/payments/apple/transactions",
                                  json={"signed_transaction": first}, headers=h1)).status_code == 200
    # The owner's signed transaction replayed from another account.
    r = await env.client.post("/payments/apple/transactions",
                              json={"signed_transaction": first, "source": "restore"}, headers=h2)
    assert r.status_code == 409 and r.json()["detail"]["code"] == "purchase_belongs_to_another_account"
    # A renewal of the same original purchase, without a token, from another account.
    renewal = apple.tx(tid="2000000002", oid="2000000001")
    r = await env.client.post("/payments/apple/transactions",
                              json={"signed_transaction": renewal, "source": "restore"}, headers=h2)
    assert r.status_code == 409
    assert ent.active_subscriptions(await _org(env, other)) == {}


async def test_wrong_bundle_unknown_product_and_expired_are_refused(env, apple):
    user, headers = await _account(env)
    post = lambda t: env.client.post("/payments/apple/transactions",  # noqa: E731
                                     json={"signed_transaction": t}, headers=headers)
    assert (await post(apple.tx(user_id=user.id, bundle="com.evil.app"))).status_code == 403
    assert (await post(apple.tx(user_id=user.id, product="fyona.gold.forever"))).status_code == 400
    r = await post(apple.tx(user_id=user.id, start=NOW - timedelta(days=400)))
    assert r.status_code == 200 and r.json()["data"]["status"] == "expired"
    assert ent.active_subscriptions(await _org(env, user)) == {}


async def test_renewal_and_refund_by_server_notification(env, apple, monkeypatch):
    user, headers = await _account(env)
    first = apple.tx(user_id=user.id, tid="3000000001", days=10)
    assert (await env.client.post("/payments/apple/transactions",
                                  json={"signed_transaction": first}, headers=headers)).status_code == 200

    def note(kind, tx, uuid=None):
        return {"signedPayload": apple.sign({
            "notificationType": kind, "notificationUUID": uuid or str(uuid4()),
            "data": {"bundleId": "com.fyona.erp.fyonaFlutter", "environment": "Sandbox",
                     "signedTransactionInfo": tx}})}

    renewed = apple.tx(tid="3000000002", oid="3000000001", start=NOW + timedelta(days=10), days=365,
                       appAccountToken=str(user.id))
    payload = note("DID_RENEW", renewed, uuid="n-1")
    assert (await env.client.post("/payments/apple/notifications", json=payload)).status_code == 200
    end = ent.aware(ent.active_subscriptions(await _org(env, user))["business"]["end_date"])
    assert end > NOW + timedelta(days=370)
    # Apple redelivers the same notification: processed once.
    assert (await env.client.post("/payments/apple/notifications", json=payload)).status_code == 200
    async with env.factory() as db:
        rows = (await db.execute(select(AppleIapTransaction))).scalars().all()
    assert len(rows) == 2

    refunded = apple.tx(tid="3000000002", oid="3000000001", start=NOW + timedelta(days=10), days=365,
                        revoked=True)
    assert (await env.client.post("/payments/apple/notifications",
                                  json=note("REFUND", refunded))).status_code == 200
    assert "business" not in ent.active_subscriptions(await _org(env, user))
    # A forged notification (foreign CA) is refused.
    forger = FakeApple()
    bad = {"signedPayload": forger.sign({"notificationType": "DID_RENEW", "notificationUUID": "x",
                                         "data": {"bundleId": "com.fyona.erp.fyonaFlutter",
                                                  "environment": "Sandbox"}})}
    assert (await env.client.post("/payments/apple/notifications", json=bad)).status_code == 400


async def test_premium_never_stacks_with_an_individual_plan(env, apple):
    user, headers = await _account(env)
    async with env.factory() as db:
        org = await db.get(Organization, user.organization_id)
        ent.activate(org, "premium", days=200)
        await db.commit()
    r = await env.client.post("/payments/apple/transactions",
                              json={"signed_transaction": apple.tx(user_id=user.id)}, headers=headers)
    assert r.status_code == 200 and r.json()["data"]["status"] == "conflict"
    assert set(ent.active_subscriptions(await _org(env, user))) == {"premium"}


async def test_config_exposes_products_but_no_secret(env, monkeypatch):
    monkeypatch.setenv("APPLE_IAP_ENABLED", "true")
    r = await env.client.get("/payments/apple/config")
    data = r.json()["data"]
    assert data["enabled"] is True
    assert {p["product_id"] for p in data["products"]} == {
        "fyona.personal.yearly", "fyona.business.yearly", "fyona.super.yearly"}
    assert data["external_purchase_storefronts"] == ["USA"]
    assert "key" not in r.text.lower()
