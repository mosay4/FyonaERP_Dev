"""FYONA red team («المهاجم العنيد», owner 06-12).

One persona whose only job is to break the server: it holds the accounts a
real attacker could get — a Business owner (merchant), a limited employee, a
fully trusted employee, a Personal-only customer, an unrelated merchant of
another company, and a user whose subscription is over — and uses them
against every route the API exposes.

Runs against a throw-away PostgreSQL (tools/ci/backend_tests.sh or
tools/claude/backend_tests.sh: FYONA_TEST_CUTOVER_SOCKET), never a real
database. Findings are collected in a report (REDTEAM_REPORT, JSON) and any
finding fails the run.
"""
from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

API = "/api/v1"
FINDINGS: list[dict] = []


def finding(kind: str, severity: str, where: str, detail: str) -> None:
    FINDINGS.append({"kind": kind, "severity": severity, "where": where, "detail": detail[:600]})


def pytest_sessionfinish(session, exitstatus):  # noqa: ARG001 - pytest hook
    out = os.environ.get("REDTEAM_REPORT") or "/tmp/opencode/redteam-report.json"
    if os.path.isdir(os.path.dirname(out)):
        with open(out, "w", encoding="utf-8") as fh:
            json.dump(FINDINGS, fh, ensure_ascii=False, indent=1)


@dataclass
class Persona:
    name: str
    user_id: object
    org_id: object
    token: str
    branch_token: str | None = None
    extra: dict = field(default_factory=dict)

    def headers(self, branch: bool = True) -> dict:
        h = {"Authorization": f"Bearer {self.token}"}
        if branch and self.branch_token:
            h["X-Branch-Token"] = self.branch_token
        return h


@pytest.fixture(scope="session")
def anyio_backend():
    return "asyncio"


@pytest_asyncio.fixture
async def world():
    socket = os.environ.get("FYONA_TEST_CUTOVER_SOCKET")
    if socket is None:
        pytest.skip("red team runs on a throw-away PostgreSQL (backend_tests.sh)")
    from app.core.database import Base, async_session_factory, engine
    import app.main  # noqa: F401 - every router and entity
    from app.core.security import create_access_token
    from app.domain.entities.auth_entities import Organization, User, UserSession
    from app.domain.entities.branch_entities import BranchMember
    from app.domain.entities.employee_workspace_entities import EmployeeWorkspace
    from app.domain.entities.finance_entities import BankAccount
    from app.domain.entities.hr_entities import Employee
    from app.domain.entities.sale_entities import Branch
    from app.domain.services.branch_service import issue_scope_token
    from app.api.v1.employees import default_permissions

    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime.now(timezone.utc)
    tag = uuid4().hex[:8]
    personas: dict[str, Persona] = {}
    async with async_session_factory() as db:
        def org(name, plan="business", active=True):
            return Organization(
                name=name, slug=f"{name.lower().replace(' ', '-')}-{tag}-{uuid4().hex[:4]}",
                subscription_plan=plan,
                subscription_status="active" if active else "expired",
                subscription_start_date=now - timedelta(days=40),
                subscription_end_date=now + timedelta(days=30) if active else now - timedelta(days=1))
        merchant_org, rival_org = org("Merchant"), org("Rival")
        worker_org, trusted_org = org("Worker", "personal"), org("Trusted", "personal")
        customer_org, expired_org = org("Customer", "personal"), org("Expired", "personal", active=False)
        orgs = [merchant_org, rival_org, worker_org, trusted_org, customer_org, expired_org]
        db.add_all(orgs)
        await db.flush()
        users = {}
        for key, o, phone, code in [
            ("merchant", merchant_org, "+967770000001", "700001"),
            ("rival", rival_org, "+967770000002", "700002"),
            ("worker", worker_org, "+967770000003", "700003"),
            ("trusted", trusted_org, "+967770000004", "700004"),
            ("customer", customer_org, "+967770000005", "700005"),
            ("expired", expired_org, "+967770000006", "700006"),
        ]:
            u = User(organization_id=o.id, full_name=key.title(), role="owner",
                     email=f"{key}-{tag}@redteam.test", status="active",
                     phone=phone, phone_country="YE", public_code=str(int(code) + int(tag[:4], 16) % 200000)[:6])
            db.add(u)
            users[key] = u
        await db.flush()
        sessions = {}
        for key, u in users.items():
            s = UserSession(user_id=u.id, refresh_token=uuid4().hex, is_active=True,
                            expires_at=now + timedelta(days=1))
            db.add(s)
            sessions[key] = s
        main = Branch(organization_id=merchant_org.id, name="Main", is_default=True, is_active=True)
        secret = Branch(organization_id=merchant_org.id, name="Secret", is_default=False, is_active=True)
        rival_main = Branch(organization_id=rival_org.id, name="Rival main", is_default=True, is_active=True)
        db.add_all([main, secret, rival_main])
        await db.flush()
        db.add_all([
            BankAccount(organization_id=merchant_org.id, branch_id=main.id, bank_name="Main bank",
                        account_number=f"{tag}-1", account_name="Main", currency="YER", balance=1000),
            BankAccount(organization_id=merchant_org.id, branch_id=secret.id, bank_name="Secret bank",
                        account_number=f"{tag}-2", account_name="Secret", currency="YER", balance=99000),
            BankAccount(organization_id=rival_org.id, branch_id=rival_main.id, bank_name="Rival bank",
                        account_number=f"{tag}-3", account_name="Rival", currency="YER", balance=5000),
        ])
        limited = {k: False for k in default_permissions()}
        limited.update({"dashboard": True, "sales": True, "sales.create": True})
        for key, perms in (("worker", limited), ("trusted", default_permissions())):
            emp = Employee(organization_id=merchant_org.id, employee_code=f"{key}-{tag}",
                           full_name=key.title(), salary=100)
            db.add(emp)
            await db.flush()
            db.add(EmployeeWorkspace(employee_id=emp.id, organization_id=merchant_org.id,
                                     linked_user_id=users[key].id, permissions=json.dumps(perms),
                                     branch_ids=json.dumps([str(main.id)])))
            db.add(BranchMember(organization_id=merchant_org.id, user_id=users[key].id, status="active",
                                branch_ids=json.dumps([str(main.id)]), all_branches=False,
                                permissions=json.dumps(perms)))
            users[key].extra_employee_id = emp.id
        await db.commit()

        def make(key, o, branch=None, role="owner"):
            u = users[key]
            p = Persona(key, u.id, o.id, create_access_token(str(u.id), str(o.id), role, str(sessions[key].id)))
            if branch is not None:
                p.branch_token = issue_scope_token(u.id, branch.organization_id, branch.id, False)
            return p

        personas["merchant"] = make("merchant", merchant_org, main)
        personas["rival"] = make("rival", rival_org, rival_main)
        # Employees act inside the merchant's company with their own account.
        personas["worker"] = make("worker", worker_org, main)
        personas["trusted"] = make("trusted", trusted_org, main)
        personas["customer"] = make("customer", customer_org)
        personas["expired"] = make("expired", expired_org)
        personas["worker"].extra = {"employee_id": users["worker"].extra_employee_id}
        personas["trusted"].extra = {"employee_id": users["trusted"].extra_employee_id}
        ids = {"main": main.id, "secret": secret.id, "rival_main": rival_main.id,
               "merchant_org": merchant_org.id, "rival_org": rival_org.id,
               "users": {k: u.id for k, u in users.items()},
               "codes": {k: u.public_code for k, u in users.items()}}

    from app.main import app
    address = uuid4().bytes
    transport = ASGITransport(app=app, client=(f"10.{address[0]}.{address[1]}.{address[2]}", 4444),
                              raise_app_exceptions=False)
    try:
        async with AsyncClient(transport=transport, base_url="http://localhost") as http:
            yield {"http": http, "p": personas, "ids": ids}
    finally:
        await engine.dispose()  # the next test runs on a new event loop
