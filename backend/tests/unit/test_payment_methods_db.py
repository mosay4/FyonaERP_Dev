"""Owner 11-12: payment-method switches through the real endpoints on the
throw-away PostgreSQL: admin saves → public controls show it → a bank
transfer request is refused while bank transfer is off."""
import os
import uuid

import pytest
from fastapi import HTTPException
from sqlalchemy import text
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

pytestmark = pytest.mark.skipif(not os.environ.get("FYONA_TEST_CUTOVER_SOCKET"), reason="needs the throw-away PostgreSQL")


@pytest.mark.asyncio
async def test_switches_reach_the_app_and_block_bank_transfer():
    import app.main  # noqa: F401
    from app.api.v1 import admin, subscription
    from app.core.database import Base

    engine = create_async_engine(os.environ["DATABASE_URL"])
    async with engine.begin() as c:
        await c.run_sync(lambda sync: Base.metadata.create_all(sync))
    Session = async_sessionmaker(engine, expire_on_commit=False)

    async with Session() as s:
        body = admin.ControlsUpdate(payment_methods={
            "accounts": [{"id": "shamcash", "enabled": False}, {"id": "jeeb", "number": "999000"}],
            "stripe": False,
        })
        await admin.update_admin_controls(body, db=s, _=None)
    async with Session() as s:
        pm = (await admin.get_public_controls(db=s)).body
    import json
    pm = json.loads(pm)["data"]["payment_methods"]
    by = {a["id"]: a for a in pm["accounts"]}
    assert by["shamcash"]["enabled"] is False and by["jeeb"]["number"] == "999000"
    assert by["western_union"]["number"] == "780141191"
    assert pm["stripe"] is False and pm["bank_transfer"] is True

    async with Session() as s:
        await admin.update_admin_controls(admin.ControlsUpdate(payment_methods={"bank_transfer": False}), db=s, _=None)
    async with Session() as s:
        with pytest.raises(HTTPException) as e:
            await subscription.subscribe(plan_id=1, period="yearly", currency="SAR", amount=0.0, proof_image=None,
                                         proof_images=None, user_id=uuid.uuid4(), org_id=str(uuid.uuid4()), db=s)
        assert e.value.status_code == 400 and "متوقف" in e.value.detail
    # back on, other settings kept; Stripe back on for the next tests
    async with Session() as s:
        await admin.update_admin_controls(admin.ControlsUpdate(payment_methods={"bank_transfer": True, "stripe": True}), db=s, _=None)
        await s.execute(text("SELECT 1"))
    async with Session() as s:
        pm = json.loads((await admin.get_public_controls(db=s)).body)["data"]["payment_methods"]
    assert pm["bank_transfer"] is True and pm["stripe"] is True
    assert {a["id"]: a for a in pm["accounts"]}["shamcash"]["enabled"] is False
    await engine.dispose()
