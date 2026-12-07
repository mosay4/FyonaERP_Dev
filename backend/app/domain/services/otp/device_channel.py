"""new_device approvals over the trusted-device channel.

FCM DATA message ``{type: 'login_approval', approval_id}`` (never the code;
the client renders a private notification) + an in-app notification row
with route ``/security/approvals?id=…``. The code itself is fetched by a
trusted device with a fresh key proof (POST /auth2/approvals/{id}/code).

Android paints the data message itself, even when the app is closed. An
iPhone never shows a data-only message while the app is closed, so iPhone
tokens get the same event as a VISIBLE push (generic text, never the code)
that opens the approvals screen (07-12).
"""

from __future__ import annotations

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.domain.entities.auth2_entities import OtpChallenge
from app.domain.entities.auth_entities import User
from app.domain.entities.notification_entities import AppNotification


def approval_text(purpose: str) -> tuple[str, str]:
    """What the lock screen may show: what was asked, never the code."""
    if purpose == "business_reset":
        return ("طلب تصفير حساب الأعمال من جهاز آخر",
                "افتح التطبيق على جهازك الرئيسي لعرض رمز التصفير. لا تشارك الرمز مع أي شخص.")
    if purpose == "password_change":
        return ("طلب تغيير كلمة المرور من جهاز آخر",
                "افتح التطبيق على جهازك الرئيسي لعرض الرمز. لا تشارك الرمز مع أي شخص.")
    return ("محاولة تسجيل دخول من جهاز جديد",
            "افتح التطبيق على جهازك الموثوق لعرض رمز الموافقة. لا تشارك الرمز مع أي شخص.")


async def notify_approval(db: AsyncSession, ch: OtpChallenge) -> None:
    if ch.user_id is None:
        return
    org_id = (await db.execute(
        select(User.organization_id).where(User.id == ch.user_id))).scalar_one_or_none()
    if org_id is not None:
        pw = ch.purpose == "password_change"
        reset = ch.purpose == "business_reset"
        event_id = f"login_approval:{ch.id}:{ch.resend_count}"
        exists = (await db.execute(select(AppNotification.id).where(
            AppNotification.organization_id == org_id,
            AppNotification.event_id == event_id))).first()
        if not exists:
            db.add(AppNotification(
                organization_id=org_id, user_id=ch.user_id, type="warning",
                title=("طلب تصفير حساب الأعمال من جهاز آخر" if reset
                       else "طلب تغيير كلمة المرور من جهاز آخر" if pw
                       else "محاولة تسجيل دخول من جهاز جديد"),
                message=("افتح التطبيق على جهازك الرئيسي لعرض رمز تصفير حساب الأعمال. "
                         "إذا لم تكن أنت، اضغط «ليس أنا» ولا تشارك الرمز." if reset else
                         "افتح التطبيق على جهازك الرئيسي لعرض رمز تغيير كلمة المرور. "
                         "لا تشارك الرمز مع أي شخص." if pw else
                         "افتح التطبيق على جهازك الموثوق لعرض رمز الموافقة. "
                         "لا تشارك الرمز مع أي شخص."),
                action="open_screen", action_payload="security_approvals",
                is_system=True, is_read=False, domain="main",
                event_id=event_id, route=f"/security/approvals?id={ch.id}",
            ))
            await db.flush()
    from app.domain.services import push_service

    tokens = await push_service.tokens_for_users(db, [ch.user_id])
    if tokens:
        data = {"type": "login_approval", "approval_id": str(ch.id),
                **({"kind": ch.purpose} if ch.purpose != "new_device" else {})}
        try:
            plats = await push_service.token_platforms(db, tokens)
        except Exception:  # noqa: BLE001
            plats = {}
        apple = [t for t in tokens if plats.get(t) == "ios"]
        others = [t for t in tokens if t not in set(apple)]
        result = {"sent": 0, "failed": 0, "invalid_tokens": []}
        if others:
            result = await push_service._send_data_push_bounded(others, data=data)
        if apple:
            title, body = approval_text(ch.purpose)
            seen = await push_service._send_push_bounded(
                apple, title=title, body=body,
                data={**data, "action": "open_screen",
                      "action_payload": f"/security/approvals?id={ch.id}",
                      "notif_tag": f"login_approval:{ch.id}"})
            result = {"sent": int(result.get("sent") or 0) + int(seen.get("sent") or 0),
                      "failed": int(result.get("failed") or 0) + int(seen.get("failed") or 0),
                      "invalid_tokens": list(result.get("invalid_tokens") or [])
                      + list(seen.get("invalid_tokens") or [])}
        invalid = (result or {}).get("invalid_tokens") or []
        if invalid:
            await push_service.deactivate_tokens(db, invalid)
