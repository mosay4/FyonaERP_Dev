"""Subscription billing belongs to the account, not to a store workspace.

Regression (owner 05-12): paying by card answered «merchant_subscription_expired»
because /payments/stripe/* was treated as a Business data-plane path.
"""
from app.core.business_context import is_business_path

from tests.unit.auth2_support import PASSWORD, PHONE, DeviceKey, auth_headers, env, proof  # noqa: F401


def test_account_billing_is_not_a_business_path():
    for path in ("/api/v1/payments/stripe/create-payment-intent",
                 "/api/v1/payments/stripe/create-checkout-session",
                 "/api/v1/payments/stripe/confirm",
                 "/api/v1/payments/apple/transactions"):
        assert not is_business_path(path), path
    # Business receipts stay Business.
    assert is_business_path("/api/v1/payments")
    assert is_business_path("/api/v1/payments/123")


async def test_unsubscribed_account_can_reach_card_checkout(env):
    dev = DeviceKey()
    r = await env.client.post("/auth2/register", json={
        "full_name": "مشترك", "phone_e164": PHONE, "password": PASSWORD,
        "device": dev.payload(), **(await proof(env, dev, "register"))})
    assert r.status_code == 200, r.text
    headers = auth_headers(r.json(), dev)
    for path in ("/payments/stripe/create-payment-intent", "/payments/stripe/create-checkout-session"):
        r = await env.client.post(path, json={
            "plan_id": "00000000-0000-0000-0000-000000000001", "period": "yearly"}, headers=headers)
        assert "merchant_subscription_expired" not in r.text, (path, r.text)
