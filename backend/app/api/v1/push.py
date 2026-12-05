"""Push device registration API — register/unregister FCM tokens."""

from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.deps import get_current_user_uuid
from app.core.database import get_db
from app.api.responses import ok, no_content
from app.core.logging import get_logger
from app.domain.services import push_service

logger = get_logger(__name__)

router = APIRouter(tags=["Push"])


class DeviceRegister(BaseModel):
    token: str = Field(..., min_length=10, max_length=600)
    platform: str = "android"


@router.post("/push/devices", summary="Register an FCM device token")
async def register_device(
    payload: DeviceRegister,
    user_id: UUID = Depends(get_current_user_uuid),
    db: AsyncSession = Depends(get_db),
):
    await push_service.register_token(
        db, user_id=user_id, token=payload.token, platform=payload.platform
    )
    logger.info("push_device_registered", user_id=str(user_id), platform=payload.platform)
    return ok(None, message="تم تسجيل الجهاز")


class PushDiagnostic(BaseModel):
    """Where the phone's push registration stopped (no token, no PII)."""
    platform: str = Field("other", max_length=12)
    stage: str = Field(..., max_length=24)  # firebase|permission|apns|fcm_token|server|ok
    detail: str = Field("", max_length=120)
    permission: str = Field("", max_length=24)
    app_version: str = Field("", max_length=40)


@router.post("/push/diagnostics", summary="Report the push registration outcome")
async def push_diagnostic(
    payload: PushDiagnostic,
    user_id: UUID = Depends(get_current_user_uuid),
):
    # Logged only (owner 05-12: iPhone pushes never arrived and the phone's
    # side could not be seen from the server).
    logger.info("push_client_diagnostic", user_id=str(user_id), platform=payload.platform,
                stage=payload.stage, detail=payload.detail, permission=payload.permission,
                app_version=payload.app_version)
    return ok(None)


@router.delete("/push/devices/{token}", summary="Unregister an FCM device token")
async def unregister_device(
    token: str,
    _user_id: UUID = Depends(get_current_user_uuid),
    db: AsyncSession = Depends(get_db),
):
    await push_service.unregister_token(db, token=token)
    return no_content(message="تم حذف الجهاز")
