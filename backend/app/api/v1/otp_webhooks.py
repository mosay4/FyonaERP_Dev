"""Delivery-receipt webhooks for the OTP engine.

* GET  /webhooks/whatsapp — Meta verification (hub.challenge echo when
  hub.verify_token matches WHATSAPP_VERIFY_TOKEN, constant time).
* POST /webhooks/whatsapp — X-Hub-Signature-256 = HMAC-SHA256(app secret,
  raw body); secret = META_WEBHOOK_APP_SECRET only (the app the WABA is
  subscribed to). Status receipts are applied idempotently.
* POST /webhooks/smsto/{token} — per-message callback URL; ``token`` =
  ``<delivery_id>.<HMAC(delivery_id)>`` (SMS.to has no global secret).
  Parsing is tolerant (JSON or form; several field spellings).
* POST /webhooks/quickconnect — Quick Connect (Yemen SMS) message status,
  X-QC-Signature = hex HMAC-SHA256(webhook secret, raw body).
* POST /webhooks/smsto-verify/{token} — the SMS.to Verify application
  callback (WhatsApp, owner 04-12). SMS.to signs nothing, so the body is a
  hint only: its tracking id must belong to one of our WhatsApp deliveries,
  and the status applied is the one read back from SMS.to with our key.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import re
from typing import Optional
from urllib.parse import parse_qs

from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.database import get_db
from app.core.logging import get_logger
from app.domain.services.otp import engine, regional
from app.domain.entities.auth2_entities import OtpDelivery
from app.domain.services.otp.secrets_box import check_token, sign_token

router = APIRouter(tags=["Webhooks"])
logger = get_logger("otp_webhooks")
MAX_BODY = 512 * 1024


def _webhook_secret() -> Optional[str]:
    return settings.META_WEBHOOK_APP_SECRET


def valid_meta_signature(raw: bytes, header: Optional[str], secret: Optional[str]) -> bool:
    if not secret or not header or not header.startswith("sha256="):
        return False
    expected = hmac.new(secret.encode("utf-8"), raw, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, header[len("sha256="):].strip().lower())


@router.get("/webhooks/whatsapp")
async def whatsapp_verify(request: Request):
    q = request.query_params
    token = q.get("hub.verify_token") or ""
    configured = settings.WHATSAPP_VERIFY_TOKEN or ""
    if (q.get("hub.mode") == "subscribe" and configured
            and hmac.compare_digest(token.encode(), configured.encode())):
        return PlainTextResponse(q.get("hub.challenge") or "")
    return PlainTextResponse("forbidden", status_code=403)


def iter_whatsapp_statuses(payload: dict):
    for entry in (payload or {}).get("entry") or []:
        for change in (entry or {}).get("changes") or []:
            value = (change or {}).get("value") or {}
            for st in value.get("statuses") or []:
                if not isinstance(st, dict) or not st.get("id") or not st.get("status"):
                    continue
                errors = st.get("errors") or []
                code = None
                if errors and isinstance(errors[0], dict) and errors[0].get("code") is not None:
                    code = str(errors[0].get("code"))
                yield str(st["id"]), str(st["status"]), code, str(st.get("timestamp") or "")


@router.post("/webhooks/whatsapp")
async def whatsapp_events(request: Request, db: AsyncSession = Depends(get_db)):
    raw = await request.body()
    if len(raw) > MAX_BODY:
        return JSONResponse({"ok": False}, status_code=413)
    if not valid_meta_signature(raw, request.headers.get("X-Hub-Signature-256"),
                                _webhook_secret()):
        logger.warning("whatsapp_webhook_bad_signature")
        return JSONResponse({"ok": False}, status_code=401)
    try:
        payload = json.loads(raw.decode("utf-8") or "{}")
    except ValueError:
        return JSONResponse({"ok": False}, status_code=400)
    to_process = []
    applied = 0
    for message_id, status, code, _ts in iter_whatsapp_statuses(payload):
        cid = await engine.apply_whatsapp_status(
            db, message_id=message_id, status=status, error_code=code)
        applied += 1
        engine.note_receipt()  # a real message status from Meta: receipts flow
        if cid is not None:
            to_process.append(cid)
    await db.commit()
    for cid in to_process:
        engine.kick(cid)
    # Diagnostics only: kinds and counts, never numbers or content.
    fields = sorted({str((c or {}).get("field")) for e in (payload or {}).get("entry") or []
                     for c in (e or {}).get("changes") or []})[:8]
    incoming = sum(len(((c or {}).get("value") or {}).get("messages") or [])
                   for e in (payload or {}).get("entry") or []
                   for c in (e or {}).get("changes") or [])
    logger.info("whatsapp_webhook", fields=fields, statuses=applied, incoming=incoming)
    return {"ok": True, "applied": applied}


def _first(data: dict, *names) -> Optional[str]:
    for name in names:
        value = data.get(name)
        if isinstance(value, list):
            value = value[0] if value else None
        if value not in (None, ""):
            return str(value)
    return None


@router.post("/webhooks/smsto/{token}")
async def smsto_callback(token: str, request: Request, db: AsyncSession = Depends(get_db)):
    delivery_id, _, sig = token.partition(".")
    if not delivery_id or not sig or not check_token("smsto", delivery_id, sig):
        return JSONResponse({"ok": False}, status_code=404)
    raw = await request.body()
    if len(raw) > MAX_BODY:
        return JSONResponse({"ok": False}, status_code=413)
    data: dict = {}
    try:
        parsed = json.loads(raw.decode("utf-8") or "{}")
        data = parsed if isinstance(parsed, dict) else {}
        if isinstance(data.get("data"), dict):
            data = {**data["data"], **{k: v for k, v in data.items() if k != "data"}}
    except ValueError:
        data = {k: v for k, v in parse_qs(raw.decode("utf-8", "ignore")).items()}
    data.update({k: v for k, v in request.query_params.items() if k not in data})
    status = _first(data, "status", "state", "delivery_status", "deliveryStatus", "dlr_status")
    if not status:
        return {"ok": True, "applied": 0}
    error = _first(data, "error_code", "errorCode", "error", "reason")
    try:
        await engine.apply_sms_status(db, delivery_id=delivery_id, status=status,
                                      error_code=error and error[:40])
    except ValueError:
        return JSONResponse({"ok": False}, status_code=404)
    await db.commit()
    return {"ok": True, "applied": 1}


# ── Tawked (Saudi WhatsApp receipts, owner 04-12) ──
TAWKED_MAX_SKEW_MS = 5 * 60 * 1000
_TAWKED_EVENTS = {"message.sent": "sent", "message.delivered": "delivered",
                  "message.read": "read", "message.failed": "failed"}


def valid_tawked_signature(raw: bytes, timestamp: Optional[str], signature: Optional[str],
                           secret: Optional[str], now_ms: Optional[int] = None) -> bool:
    """hex HMAC-SHA256(secret, "{timestamp}.{raw body}"), timestamp in ms and
    within 5 minutes (a replayed old receipt is refused)."""
    if not secret or not timestamp or not signature:
        return False
    try:
        ts = int(timestamp)
    except ValueError:
        return False
    import time as _time
    now_ms = now_ms if now_ms is not None else int(_time.time() * 1000)
    if abs(now_ms - ts) > TAWKED_MAX_SKEW_MS:
        return False
    expected = hmac.new(secret.encode("utf-8"), f"{timestamp}.".encode("utf-8") + raw,
                        hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, signature.strip().lower())


def tawked_status(event: Optional[str], payload: dict) -> Optional[tuple[str, str, Optional[str]]]:
    """(message_id, status, error_code) of a Tawked WhatsApp event, else None."""
    event = (event or payload.get("event") or payload.get("type") or "").strip().lower()
    status = _TAWKED_EVENTS.get(event)
    if status is None:
        return None
    data = payload.get("data") if isinstance(payload.get("data"), dict) else payload
    msg = data.get("message") if isinstance(data.get("message"), dict) else data
    mid = msg.get("id") or msg.get("message_id") or data.get("message_id")
    if not mid:
        return None
    err = msg.get("error") if isinstance(msg.get("error"), dict) else {}
    code = err.get("code")
    return str(mid), status, (f"tawked_{code}" if code is not None else None)


@router.post("/webhooks/tawked")
async def tawked_events(request: Request, db: AsyncSession = Depends(get_db)):
    raw = await request.body()
    if len(raw) > MAX_BODY:
        return JSONResponse({"ok": False}, status_code=413)
    if not valid_tawked_signature(raw, request.headers.get("tawked-timestamp"),
                                  request.headers.get("tawked-signature"),
                                  settings.TAWKED_WEBHOOK_SECRET):
        logger.warning("tawked_webhook_bad_signature")
        return JSONResponse({"ok": False}, status_code=401)
    try:
        payload = json.loads(raw.decode("utf-8") or "{}")
    except ValueError:
        return JSONResponse({"ok": False}, status_code=400)
    found = tawked_status(request.headers.get("tawked-event"),
                          payload if isinstance(payload, dict) else {})
    if found is None:
        return {"ok": True, "applied": 0}  # verification.* and other events
    message_id, status, code = found
    cid = await engine.apply_whatsapp_status(db, message_id=message_id, status=status,
                                             error_code=code)
    engine.note_receipt()
    await db.commit()
    if cid is not None:
        engine.kick(cid)
    logger.info("tawked_webhook", status=status)
    return {"ok": True, "applied": 1}


# ── SMS.to Verify (WhatsApp for every country, owner 04-12) ──
SMSTO_VERIFY_LABEL = "smsto_verify"
_TRACKING_ID = re.compile(r"[A-Za-z0-9_-]{1,80}")


def smsto_verify_callback_token() -> str:
    """The secret part of the callback URL set on the SMS.to Verify app."""
    return sign_token(SMSTO_VERIFY_LABEL, "callback")


def _smsto_fields(raw: bytes, query) -> dict:
    data: dict = {}
    try:
        parsed = json.loads(raw.decode("utf-8") or "{}")
        data = parsed if isinstance(parsed, dict) else {}
    except ValueError:
        data = {k: v for k, v in parse_qs(raw.decode("utf-8", "ignore")).items()}
    for inner in ("data", "verification", "payload"):
        if isinstance(data.get(inner), dict):
            data = {**data[inner], **{k: v for k, v in data.items() if k != inner}}
    data.update({k: v for k, v in query.items() if k not in data})
    return data


@router.api_route("/webhooks/smsto-verify/{token}", methods=["GET", "POST"])
async def smsto_verify_events(token: str, request: Request,
                              db: AsyncSession = Depends(get_db)):
    if not check_token(SMSTO_VERIFY_LABEL, "callback", token):
        return JSONResponse({"ok": False}, status_code=404)
    raw = await request.body()
    if len(raw) > MAX_BODY:
        return JSONResponse({"ok": False}, status_code=413)
    data = _smsto_fields(raw, request.query_params)
    tracking = _first(data, "trackingId", "tracking_id", "verification_id",
                      "verificationId", "id")
    if not tracking or not _TRACKING_ID.fullmatch(tracking):
        return {"ok": True, "applied": 0}
    message_id = f"{regional.SMSTO_VERIFY}{tracking}"
    known = (await db.execute(select(OtpDelivery.id).where(
        OtpDelivery.provider_message_id == message_id,
        OtpDelivery.channel == "whatsapp"))).first()
    if known is None:
        return {"ok": True, "applied": 0}  # not ours: nothing is read or sent
    # The body is unsigned: the status comes from SMS.to itself.
    found = await regional.SmsToVerifyWhatsApp().fetch_status(message_id)
    if found is None or found[0] not in ("delivered", "read", "failed"):
        return {"ok": True, "applied": 0}  # still pending / unreadable
    status, code = found
    cid = await engine.apply_whatsapp_status(db, message_id=message_id, status=status,
                                             error_code=code)
    engine.note_receipt()
    await db.commit()
    if cid is not None:
        engine.kick(cid)
    logger.info("smsto_verify_webhook", status=status)
    return {"ok": True, "applied": 1}


# ── Quick Connect (Yemen SMS status, owner 04-12) ──
_QC_EVENTS = {"message.sent": "sent", "message.delivered": "delivered",
              "message.read": "delivered", "message.failed": "failed"}


def valid_qc_signature(raw: bytes, header: Optional[str], secret: Optional[str]) -> bool:
    if not secret or not header:
        return False
    sig = header.strip().lower()
    if sig.startswith("sha256="):
        sig = sig[len("sha256="):]
    expected = hmac.new(secret.encode("utf-8"), raw, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, sig)


def qc_status(event: Optional[str], payload: dict) -> Optional[tuple[str, str, Optional[str]]]:
    """(message_id, status, error_code) of a Quick Connect event, else None."""
    data = payload.get("data") if isinstance(payload.get("data"), dict) else payload
    msg = data.get("message") if isinstance(data.get("message"), dict) else data
    event = (event or payload.get("event") or payload.get("type") or "").strip().lower()
    status = _QC_EVENTS.get(event)
    if status is None:
        raw_status = str(msg.get("status") or data.get("status") or "").strip().lower()
        status = {"sent": "sent", "delivered": "delivered", "read": "delivered",
                  "failed": "failed"}.get(raw_status)
    mid = msg.get("message_id") or msg.get("id") or data.get("message_id")
    if status is None or not mid:
        return None
    reason = msg.get("error") or msg.get("error_code") or msg.get("reason")
    if isinstance(reason, dict):
        reason = reason.get("code") or reason.get("message")
    code = f"qc_{str(reason)[:30]}" if (status == "failed" and reason) else None
    return str(mid), status, code


@router.post("/webhooks/quickconnect")
async def quickconnect_events(request: Request, db: AsyncSession = Depends(get_db)):
    raw = await request.body()
    if len(raw) > MAX_BODY:
        return JSONResponse({"ok": False}, status_code=413)
    if not valid_qc_signature(raw, request.headers.get("X-QC-Signature"),
                              settings.SMS_QUICKCONNECT_WEBHOOK_SECRET):
        logger.warning("quickconnect_webhook_bad_signature")
        return JSONResponse({"ok": False}, status_code=401)
    try:
        payload = json.loads(raw.decode("utf-8") or "{}")
    except ValueError:
        return JSONResponse({"ok": False}, status_code=400)
    found = qc_status(request.headers.get("X-QC-Event"),
                      payload if isinstance(payload, dict) else {})
    if found is None:
        return {"ok": True, "applied": 0}
    message_id, status, code = found
    d = (await db.execute(select(OtpDelivery.id).where(
        OtpDelivery.provider_message_id.in_((f"qc:{message_id}", message_id)),
        OtpDelivery.channel == "sms"))).first()
    if d is None:
        return {"ok": True, "applied": 0}
    await engine.apply_sms_status(db, delivery_id=d[0], status=status, error_code=code)
    await db.commit()
    logger.info("quickconnect_webhook", status=status)
    return {"ok": True, "applied": 1}
