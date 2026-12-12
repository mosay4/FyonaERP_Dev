"""The real API on a throw-away database, with two signed-in devices."""
import asyncio
import json
import os
import sys
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import uvicorn


async def seed() -> dict:
    from sqlalchemy import text
    from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

    from app.api.v1 import reconciliation  # noqa: F401
    from app.core.database import Base
    from app.core.security import create_access_token
    from app.domain.entities.auth_entities import UserSession
    from app.domain.entities import (  # noqa: F401
        accounting_entities, branch_entities, business_settings_entities,
        employee_workspace_entities, hr_entities, invoice_entities,
        merchant_entities, purchase_entities, sales_entities,
    )
    from app.domain.services import business_relay as relay
    from tests.unit.test_qa_business_ledger import _seed

    engine = create_async_engine(os.environ["DATABASE_URL"])
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
        await relay.install(conn)  # as the server does when it starts
    org, owner, branch, _ = await _seed(engine, f"sync-{uuid4().hex[:12]}@example.test")
    async with engine.begin() as conn:
        # A shop in its trial: the relay asks for a live subscription.
        await conn.execute(text(
            "UPDATE organizations SET trial_end_date = now() + interval '2 days' WHERE id = :o"), {"o": org})
    # Each device signed in on its own, as the phone and the computer are.
    sessions = {}
    async with async_sessionmaker(engine).begin() as db:
        for role in ("phone", "computer"):
            sessions[role] = uuid4()
            db.add(UserSession(id=sessions[role], user_id=owner, refresh_token=uuid4().hex,
                               device_name=role, is_active=True,
                               expires_at=datetime.now(timezone.utc) + timedelta(days=1)))
    await engine.dispose()
    return {"org": str(org), "account": str(owner), "branch": str(branch),
            **{role: create_access_token(str(owner), str(org), "owner", str(sessions[role]))
               for role in ("phone", "computer")}}


if __name__ == "__main__":
    port, out = int(sys.argv[1]), sys.argv[2]
    data = asyncio.run(seed())
    from fastapi import FastAPI

    from app.api.v1 import business_relay
    # The relay's own endpoints and sign-in checks; not the whole app, whose
    # background jobs have nothing to do here.
    app = FastAPI()
    app.include_router(business_relay.router, prefix="/api/v1/business-relay")
    with open(out, "w", encoding="utf-8") as f:
        json.dump(data, f)
    uvicorn.run(app, host="127.0.0.1", port=port, log_level="warning")
