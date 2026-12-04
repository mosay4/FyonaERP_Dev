"""Who belongs to the Personal or Business section, by active package.

A customer is in a section while their organization holds an active (or
trial) package for it; Premium covers both sections.
"""
from __future__ import annotations

from datetime import datetime, timezone
from typing import Optional

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.domain.entities.auth_entities import Organization, User
from app.domain.services.section_entitlements import subscriptions as org_subscriptions

SECTIONS = ("personal", "business")


def _aw(d: datetime) -> datetime:
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def active_packages(org: Organization, now: Optional[datetime] = None) -> list[str]:
    now = now or datetime.now(timezone.utc)
    out = []
    try:
        subs = org_subscriptions(org) or {}
    except Exception:
        subs = {}
    for key, sub in subs.items():
        if not isinstance(sub, dict):
            continue
        end = sub.get("end_date")
        if isinstance(end, str):
            try:
                end = datetime.fromisoformat(end.replace("Z", "+00:00"))
            except ValueError:
                end = None
        if (sub.get("status") or "") in ("active", "trial", "trialing") and (
                not isinstance(end, datetime) or _aw(end) > now):
            out.append(key)
    return out


def in_section(org: Organization, section: str, now: Optional[datetime] = None) -> bool:
    pk = active_packages(org, now)
    return section in pk or "premium" in pk


async def section_org_ids(db: AsyncSession, section: str) -> set:
    orgs = (await db.execute(
        select(Organization).where(Organization.is_active == True)  # noqa: E712
    )).scalars().all()
    now = datetime.now(timezone.utc)
    return {o.id for o in orgs if in_section(o, section, now)}


async def section_user_ids(db: AsyncSession, section: str) -> list:
    org_ids = await section_org_ids(db, section)
    if not org_ids:
        return []
    rows = await db.execute(select(User.id).where(
        User.organization_id.in_(org_ids), User.is_platform_admin.is_not(True), User.status == "active"))
    own = list(rows.scalars().all())
    return list(dict.fromkeys(own + await section_employee_user_ids(db, section)))


async def section_employee_user_ids(db: AsyncSession, section: str) -> list:
    """Employees working in a Business workspace of a subscribed merchant
    (their own account may hold no Business package): they hear about the
    Business section too (owner 04-12)."""
    if section != "business":
        return []
    from app.domain.entities.branch_entities import BranchMember
    org_ids = await section_org_ids(db, section)
    if not org_ids:
        return []
    rows = await db.execute(select(BranchMember.user_id).join(
        User, User.id == BranchMember.user_id).where(
        BranchMember.organization_id.in_(org_ids), BranchMember.status == "active",
        User.status == "active", User.is_platform_admin.is_not(True)).distinct())
    return list(rows.scalars().all())


async def section_audience_org_ids(db: AsyncSession, section: str) -> set:
    """Organizations whose notification list should carry a section notice:
    subscribers of the section, plus the own accounts of its employees."""
    org_ids = set(await section_org_ids(db, section))
    emp = await section_employee_user_ids(db, section)
    if emp:
        rows = await db.execute(select(User.organization_id).where(User.id.in_(emp)))
        org_ids |= {r for r in rows.scalars().all() if r is not None}
    return org_ids

