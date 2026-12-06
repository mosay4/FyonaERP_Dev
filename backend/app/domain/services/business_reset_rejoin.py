"""Employees and a whole-account Business reset (owner, 06-12-2026).

«بمجرد تصفير الحساب من أحد الأجهزة يتم إخراج جميع الموظفين نهائياً … وفي حال
تم استعادة البيانات توصل طلبات للموظفين مرة أخرى تلقائياً ويوافقوا عليها
ويرجعوا».

* On reset every linked employee is unlinked (the same path as «delete
  employee»: membership revoked, old scope tokens refused, the employee's
  phone is told), and any other active branch member is revoked too. Their
  phones leave the company on their next request.
* Who was linked is remembered here — only the access facts the server
  already held (employee file id, account id, branches, permission flags);
  never any business data.
* When the owner restores a backup of the account, each of them gets a new
  job request with the same branches and permissions; they come back only
  if they accept it.
"""
from __future__ import annotations

import json
from datetime import datetime, timedelta, timezone
from uuid import UUID

from sqlalchemy import select, text, update
from sqlalchemy.ext.asyncio import AsyncSession

from ..entities.branch_entities import BranchMember
from ..entities.employee_workspace_entities import EmployeeWorkspace
from ..entities.hr_entities import Employee
from ..entities.sale_entities import Branch

TABLE = "business_reset_rejoin"
# A restore long after the reset still brings the team back, but not forever.
KEEP = timedelta(days=180)

_DDL = f"""
CREATE TABLE IF NOT EXISTS {TABLE} (
  organization_id UUID NOT NULL,
  employee_id UUID NOT NULL,
  user_id UUID NOT NULL,
  branch_ids TEXT,
  permissions TEXT NOT NULL DEFAULT '{{}}',
  created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (organization_id, employee_id)
)
"""


def _id(db: AsyncSession, value):
    """A UUID for a raw query: PostgreSQL takes it as is, SQLite (tests) as text."""
    if value is None or db.bind.dialect.name == "postgresql":
        return value
    return str(value)


async def _install(db: AsyncSession) -> None:
    await db.execute(text(_DDL))


async def remove_all_employees(db: AsyncSession, org: UUID, actor: UUID) -> list[dict]:
    """Unlinks every employee of [org] and revokes every other member. Call
    inside the reset's transaction. Returns the notices to push after the
    commit ({recipient_ids, title, message})."""
    from .employee_unlink_service import unlink_employee

    await _install(db)
    linked = (await db.execute(select(EmployeeWorkspace, Employee)
        .join(Employee, Employee.id == EmployeeWorkspace.employee_id)
        .where(EmployeeWorkspace.organization_id == org,
               EmployeeWorkspace.linked_user_id.is_not(None),
               Employee.is_deleted.is_(False)))).all()
    # A new reset replaces what an older one remembered.
    await db.execute(text(f"DELETE FROM {TABLE} WHERE organization_id = :o"), {"o": _id(db, org)})
    notices = []
    for ws, employee in linked:
        await db.execute(text(f"""
            INSERT INTO {TABLE} (organization_id, employee_id, user_id, branch_ids, permissions)
            VALUES (:o, :e, :u, :b, :p)
            ON CONFLICT (organization_id, employee_id) DO UPDATE
              SET user_id = EXCLUDED.user_id, branch_ids = EXCLUDED.branch_ids,
                  permissions = EXCLUDED.permissions, created_at = CURRENT_TIMESTAMP
        """), {"o": _id(db, org), "e": _id(db, employee.id), "u": _id(db, ws.linked_user_id),
               "b": ws.branch_ids, "p": ws.permissions or "{}"})
        try:
            result = await unlink_employee(db, employee.id, actor)
        except Exception:
            continue
        if result.get("recipient_ids"):
            notices.append({
                "recipient_ids": result["recipient_ids"],
                "title": "تم تصفير حساب المتجر",
                "message": "صفّر التاجر حساب الأعمال، فتم إخراجك من المتجر. إذا استعاد بياناته يصلك طلب توظيف جديد.",
            })
    # Branch members without an employee file leave too.
    now = datetime.now(timezone.utc)
    await db.execute(update(BranchMember).where(
        BranchMember.organization_id == org,
        BranchMember.status != "revoked",
        BranchMember.user_id != actor,
    ).values(status="revoked", scope_valid_after=now, updated_at=now))
    await db.flush()
    return notices


async def invite_back(db: AsyncSession, org: UUID, actor: UUID) -> list:
    """After a restore: a new job request for each employee the last reset
    removed (same branches that exist again, same permissions). Returns the
    invitations to push after the commit."""
    from ...api.v1.employees import _create_invitation, _workspace_get_or_create
    from ..entities.auth_entities import User

    await _install(db)
    rows = (await db.execute(text(
        f"SELECT employee_id, user_id, branch_ids, permissions, created_at "
        f"FROM {TABLE} WHERE organization_id = :o"), {"o": _id(db, org)})).all()
    if not rows:
        return []
    active = {str(b) for b in (await db.execute(select(Branch.id).where(
        Branch.organization_id == org, Branch.is_active.is_(True),
        Branch.is_archived.is_(False)))).scalars().all()}
    cutoff = datetime.now(timezone.utc) - KEEP
    invitations = []
    for row in rows:
        if row.created_at is not None and row.created_at < cutoff:
            continue
        employee = (await db.execute(select(Employee).where(
            Employee.id == row.employee_id, Employee.organization_id == org,
            Employee.is_deleted.is_(False)))).scalar_one_or_none()
        target = await db.get(User, row.user_id)
        if employee is None or target is None or target.status != "active":
            continue
        ws = await _workspace_get_or_create(db, employee)
        if ws.linked_user_id is not None:
            continue  # already back (the owner invited them by hand)
        branch_ids = None
        if row.branch_ids is not None:
            try:
                kept = [b for b in json.loads(row.branch_ids) if str(b) in active]
            except (TypeError, ValueError):
                kept = []
            # None of their branches came back: the main branch at least.
            if not kept:
                main = (await db.execute(select(Branch.id).where(
                    Branch.organization_id == org, Branch.is_default.is_(True)))).scalar_one_or_none()
                kept = [str(main)] if main else []
            branch_ids = json.dumps(sorted(str(b) for b in kept)) if kept else None
        ws.permissions = row.permissions or "{}"
        ws.branch_ids = branch_ids
        invitations.append(await _create_invitation(
            db, org, employee, target, actor, ws.permissions, branch_ids))
    await db.execute(text(f"DELETE FROM {TABLE} WHERE organization_id = :o"), {"o": _id(db, org)})
    await db.flush()
    return invitations
