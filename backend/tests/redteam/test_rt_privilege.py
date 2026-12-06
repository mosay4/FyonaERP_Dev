"""The stubborn insider: employees, a rival company and a customer try to
climb above their rights, read what is not theirs, and wipe the account."""
from __future__ import annotations

from datetime import timedelta
from uuid import uuid4

import pytest

from .conftest import API, finding

pytestmark = pytest.mark.asyncio

REFUSED = {401, 403, 404, 409, 422}


STATUSES: list = []


def _refused(res, where, who):
    STATUSES.append((who, where, res.status_code, res.text[:120]))
    if res.status_code >= 500:
        finding("crash", "high", where, f"{who}: HTTP {res.status_code}: {res.text[:300]}")
        return False
    if res.status_code not in REFUSED and res.status_code != 400:
        finding("privilege", "critical", where, f"{who}: HTTP {res.status_code}: {res.text[:300]}")
        return False
    return True


async def test_personas_are_real(world):
    """The attack only counts if the accounts really work."""
    http, p = world["http"], world["p"]
    r = await http.get(f"{API}/branches/manage", headers=p["merchant"].headers(branch=False))
    assert r.status_code == 200, r.text
    assert {b["name"] for b in r.json()["data"]["branches"]} >= {"Main", "Secret"}
    r = await http.get(f"{API}/branches/access", headers=p["worker"].headers(branch=False))
    assert r.status_code == 200, r.text


async def test_limited_employee_cannot_act_as_owner(world):
    http, ids, worker = world["http"], world["ids"], world["p"]["worker"]
    trusted_emp = world["p"]["trusted"].extra["employee_id"]
    own_emp = worker.extra["employee_id"]
    attempts = [
        ("GET", "/branches/manage", None),
        ("POST", "/branches", {"name": "Mine now"}),
        ("PATCH", f"/branches/{ids['main']}", {"name": "Hijacked"}),
        ("DELETE", f"/branches/{ids['secret']}", None),
        ("POST", f"/branches/{ids['main']}/reset", None),
        ("POST", "/branches/reset-all", {}),
        ("GET", "/branches/members", None),
        ("POST", "/employees", {"full_name": "Ghost", "salary": 1}),
        ("PUT", f"/employees/{trusted_emp}", {"full_name": "Renamed", "permissions": {}}),
        ("PUT", f"/employees/{own_emp}", {"full_name": "Worker", "permissions": {"banks": True, "banks.balances": True}}),
        ("DELETE", f"/employees/{trusted_emp}", None),
        ("POST", f"/employees/{own_emp}/salary", {"amount": 99999}),
        ("PUT", "/business/project-settings", {"allow_negative": True}),
        ("POST", "/business/project-settings/backups", {}),
        ("PUT", "/branches/currencies", {"currencies": ["USD"]}),
        ("GET", "/employees", None),
    ]
    for method, path, body in attempts:
        r = await http.request(method, f"{API}{path}", headers=worker.headers(), json=body)
        _refused(r, f"{method} {path}", "limited employee")


async def test_employee_cannot_reach_a_branch_not_given(world):
    http, ids, worker = world["http"], world["ids"], world["p"]["worker"]
    r = await http.post(f"{API}/branches/select", headers=worker.headers(branch=False),
                        json={"branch_id": str(ids["secret"]), "organization_id": str(ids["merchant_org"])})
    _refused(r, "POST /branches/select (secret branch)", "limited employee")
    r = await http.post(f"{API}/branches/select", headers=worker.headers(branch=False),
                        json={"all": True, "organization_id": str(ids["merchant_org"])})
    if r.status_code == 200:
        token = r.json()["data"]["token"]
        r = await http.get(f"{API}/banks", headers={**worker.headers(branch=False), "X-Branch-Token": token})
        if r.status_code == 200 and "Secret bank" in r.text:
            finding("privilege", "critical", "GET /banks (all mode)", "employee saw the secret branch's bank")


async def test_rival_company_sees_nothing(world):
    http, ids, rival = world["http"], world["ids"], world["p"]["rival"]
    r = await http.post(f"{API}/branches/select", headers=rival.headers(branch=False),
                        json={"branch_id": str(ids["main"]), "organization_id": str(ids["merchant_org"])})
    _refused(r, "POST /branches/select (other company)", "rival")
    for path in ("/banks", "/employees", "/customers", "/suppliers", "/invoices", "/branches/manage"):
        r = await http.get(f"{API}{path}", headers=rival.headers())
        if r.status_code < 300 and ("Main bank" in r.text or "Secret bank" in r.text
                                    or str(ids["merchant_org"]) in r.text):
            finding("tenant_leak", "critical", f"GET {path}", f"rival saw merchant data: {r.text[:300]}")
        elif r.status_code >= 500:
            finding("crash", "high", f"GET {path}", f"rival: HTTP {r.status_code}")


async def test_reset_needs_a_real_grant(world):
    """The whole account can only be wiped with a fresh grant of the SAME
    owner (primary device or a code) — owner 06-12."""
    from app.core.jwt_compat import jwt
    from app.core.config import settings
    from app.domain.services import business_reset_events as resets
    http, p = world["http"], world["p"]
    merchant = p["merchant"]
    rival_grant = resets.issue_grant(p["rival"].user_id, "dev-x", "primary")
    claims = jwt.get_unverified_claims(resets.issue_grant(merchant.user_id, "dev-x", "primary"))
    forged = jwt.encode(claims, "attacker-key-attacker-key-attacker-key", algorithm="HS256")
    expired = jwt.encode({**claims, "exp": int(claims["exp"]) - int(timedelta(hours=1).total_seconds())},
                         settings.JWT_SECRET_KEY, algorithm=settings.JWT_ALGORITHM)
    for name, grant in (("none", None), ("rival", rival_grant), ("forged", forged),
                        ("expired", expired), ("garbage", "x.y.z")):
        r = await http.post(f"{API}/branches/reset-all", headers=merchant.headers(branch=False),
                            json={"grant": grant} if grant else {})
        if r.status_code == 200:
            finding("privilege", "critical", "POST /branches/reset-all", f"wiped with a {name} grant")
        elif r.status_code >= 500:
            finding("crash", "high", "POST /branches/reset-all", f"{name} grant: HTTP {r.status_code}")
    # A secondary device can never take the primary path.
    r = await http.post(f"{API}/auth2/business-reset/authorize", headers=merchant.headers(branch=False),
                        json={"mode": "primary"})
    _refused(r, "POST /auth2/business-reset/authorize", "no device proof")


async def test_lookups_never_leak_identity(world):
    """Searching by public code must not reveal the phone number, and the
    customer search must not enumerate expired or unknown accounts' data."""
    http, ids, merchant = world["http"], world["ids"], world["p"]["merchant"]
    code = ids["codes"]["customer"]
    r = await http.get(f"{API}/employees/lookup", headers=merchant.headers(), params={"code": code})
    if r.status_code == 200:
        user = r.json()["data"]["user"]
        if user.get("phone"):
            finding("leak", "high", "GET /employees/lookup", "searching by code revealed the phone number")
        if "email" in r.text and "@redteam.test" in r.text:
            finding("leak", "high", "GET /employees/lookup", "lookup revealed an email address")
    r = await http.post(f"{API}/merchant-links/lookup", headers=merchant.headers(),
                        json={"code": ids["codes"]["expired"]})
    if r.status_code == 200 and r.json()["data"].get("found"):
        finding("policy", "medium", "POST /merchant-links/lookup", "expired account offered for linking")
    if "@redteam.test" in r.text or "+96777" in r.text:
        finding("leak", "high", "POST /merchant-links/lookup", r.text[:300])


async def test_customer_cannot_touch_business(world):
    http, ids, customer = world["http"], world["ids"], world["p"]["customer"]
    for method, path, body in (
        ("GET", f"/me/merchant-links/{uuid4()}/debts", None),
        ("POST", "/me/merchant-links/settlement-requests", {"link_id": str(uuid4()), "amount": -5}),
        ("POST", "/branches/select", {"branch_id": str(ids["main"]), "organization_id": str(ids["merchant_org"])}),
        ("GET", "/employees", None),
    ):
        r = await http.request(method, f"{API}{path}", headers=customer.headers(), json=body)
        _refused(r, f"{method} {path}", "customer")


async def test_report_is_clean():
    from .conftest import FINDINGS
    import os
    if os.environ.get("FYONA_TEST_CUTOVER_SOCKET"):
        with open("/tmp/opencode/redteam-statuses.txt", "w") as fh:
            fh.write("\n".join(map(str, STATUSES)))
    if FINDINGS:
        lines = "\n".join(f"[{f['severity']}] {f['kind']} {f['where']}: {f['detail'][:200]}" for f in FINDINGS[:80])
        pytest.fail(f"{len(FINDINGS)} red-team findings:\n{lines}")
