"""Owner 06-12: a whole-account Business reset removes every employee for
good; restoring a backup sends each of them a new job request."""
import json

import pytest
from sqlalchemy import select

from tests.unit.test_notifications_visibility import pg_url, db  # noqa: F401
from tests.unit.test_employee_finance import seed
from app.domain.entities.branch_entities import BranchMember
from app.domain.entities.employee_workspace_entities import EmployeeInvitation, EmployeeWorkspace
from app.domain.services import business_reset_rejoin as rejoin


@pytest.mark.asyncio
async def test_reset_removes_employees_and_restore_invites_them_back(db):
    org, owner, linked, employee, branches, _ = await seed(db)
    ws = (await db.execute(select(EmployeeWorkspace).where(
        EmployeeWorkspace.employee_id == employee.id))).scalar_one()
    ws.branch_ids = json.dumps([str(branches[1].id)])
    ws.permissions = json.dumps({"sales": True, "banks": False})
    db.add(BranchMember(organization_id=org.id, user_id=linked.id, status="active",
                        branch_ids=ws.branch_ids, permissions=ws.permissions))
    await db.commit()

    notices = await rejoin.remove_all_employees(db, org.id, owner.id)
    await db.commit()
    assert notices and notices[0]["recipient_ids"] == [str(linked.id)]
    ws = (await db.execute(select(EmployeeWorkspace).where(
        EmployeeWorkspace.employee_id == employee.id)
        .execution_options(populate_existing=True))).scalar_one()
    assert ws.linked_user_id is None
    member = (await db.execute(select(BranchMember).where(
        BranchMember.organization_id == org.id, BranchMember.user_id == linked.id)
        .execution_options(populate_existing=True))).scalar_one()
    assert member.status == "revoked" and member.scope_valid_after is not None

    invitations = await rejoin.invite_back(db, org.id, owner.id)
    await db.commit()
    assert len(invitations) == 1
    inv = (await db.execute(select(EmployeeInvitation).where(
        EmployeeInvitation.employee_id == employee.id))).scalar_one()
    assert inv.status == "pending" and inv.invited_user_id == linked.id
    assert json.loads(inv.branch_ids) == [str(branches[1].id)]
    assert json.loads(inv.permissions)["sales"] is True
    # Only once: a second restore sends nothing more.
    assert await rejoin.invite_back(db, org.id, owner.id) == []


@pytest.mark.asyncio
async def test_restore_falls_back_to_main_branch_when_theirs_is_gone(db):
    org, owner, linked, employee, branches, _ = await seed(db)
    ws = (await db.execute(select(EmployeeWorkspace).where(
        EmployeeWorkspace.employee_id == employee.id))).scalar_one()
    ws.branch_ids = json.dumps([str(branches[2].id)])
    await db.commit()
    await rejoin.remove_all_employees(db, org.id, owner.id)
    branches[2].is_active = False
    await db.commit()
    await rejoin.invite_back(db, org.id, owner.id)
    await db.commit()
    inv = (await db.execute(select(EmployeeInvitation).where(
        EmployeeInvitation.employee_id == employee.id))).scalar_one()
    assert json.loads(inv.branch_ids) == [str(branches[0].id)]
