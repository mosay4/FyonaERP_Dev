"""Owner 08-12: an employee of several branches has each branch's own
permissions; the server checks the branch a request is made in."""
import json

import pytest
from starlette.requests import Request

from tests.unit.test_notifications_visibility import pg_url, db  # noqa: F401
from tests.unit.test_employee_finance import seed
from app.api.v1 import employees as api
from app.domain.entities.branch_entities import BranchMember
from app.domain.services import employee_access_policy
from app.domain.services.branch_service import issue_scope_token


def request(token=None):
    headers = [(b'x-branch-token', token.encode())] if token else []
    return Request({'type': 'http', 'method': 'GET', 'path': '/api/v1/finance/accounts',
                    'headers': headers, 'scheme': 'http', 'server': ('test', 80)})


@pytest.mark.asyncio
async def test_each_branch_has_its_own_permissions(db):
    org, owner, target, employee, branches, _ = await seed(db)
    main, second = branches[:2]
    ws = await api._workspace_get_or_create(db, employee)
    ws.linked_user_id = target.id
    ws.branch_ids = json.dumps([str(main.id), str(second.id)])
    member = BranchMember(organization_id=org.id, user_id=target.id, status='active',
        branch_ids=ws.branch_ids, all_branches=False, permissions='{}')
    db.add(member); await db.commit()

    await api.update_employee(employee.id, api.EmployeeUpdateBody(
        permissions={'banks': True},
        branch_permissions={str(main.id): {'banks': True},
                            str(second.id): {'banks': False}}),
        str(org.id), owner.id, db)
    await db.refresh(member)
    stored = json.loads(member.per_branch)
    assert stored[str(main.id)]['banks'] is True
    assert stored[str(second.id)]['banks'] is False

    def token(branch):
        return issue_scope_token(target.id, org.id, branch.id, False)
    in_main = await employee_access_policy.member_policy(db, request(token(main)), target.id)
    in_second = await employee_access_policy.member_policy(db, request(token(second)), target.id)
    assert employee_access_policy.allowed(in_main, 'banks.details') is True
    assert employee_access_policy.allowed(in_second, 'banks.details') is False

    # Changing branch two never moves branch one (and the reverse).
    await api.update_employee(employee.id, api.EmployeeUpdateBody(
        branch_permissions={str(main.id): {'banks': False},
                            str(second.id): {'banks': True}}),
        str(org.id), owner.id, db)
    in_main = await employee_access_policy.member_policy(db, request(token(main)), target.id)
    in_second = await employee_access_policy.member_policy(db, request(token(second)), target.id)
    assert employee_access_policy.allowed(in_main, 'banks') is False
    assert employee_access_policy.allowed(in_second, 'banks') is True
