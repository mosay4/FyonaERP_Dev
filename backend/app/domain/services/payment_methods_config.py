"""Payment methods the admin controls (owner 11-12).

Three switches — bank transfer, Stripe (card), Apple App Store — and the
bank-transfer accounts (title, holder name, number, on/off) the users app
shows under «تحويل بنكي». Stored inside the platform controls under
``payment_methods``; the Stripe switch is the existing ``stripe_enabled``
setting itself (one switch, never two).

The defaults are exactly what the app showed before (the international
transfer number changed to 780141191 by the owner the same day). The app
keeps the same layout; it only reads these values.
"""

from __future__ import annotations

import copy
from typing import Any

GROUPS = ("ye", "sy", "global")

DEFAULT_ACCOUNTS: list[dict[str, Any]] = [
    {"id": "qutaibi", "group": "ye", "title": "بنك القطيبي",
     "holder": "عبدالرحمن عادل القرشي", "number": "487876714", "enabled": True},
    {"id": "kuraimi", "group": "ye", "title": "بنك الكريمي ( حاسب )",
     "holder": "فيونا | FYONA", "number": "1312423", "enabled": True},
    {"id": "jeeb", "group": "ye", "title": "جيب ( مشتريات )",
     "holder": "فيونا | FYONA", "number": "945576", "enabled": True},
    {"id": "network", "group": "ye", "title": "حوالة عبر شبكة محلية",
     "holder": "عبدالرحمن عادل عبده مجاهد القرشي", "number": "٧٨٥٧١٧٥٦٠", "enabled": True},
    {"id": "shamcash", "group": "sy", "title": "شام كاش",
     "holder": "زكريا حميد ايوب", "number": "563f7e6f1dd63d917a43bb03b813ea5b", "enabled": True},
    {"id": "western_union", "group": "global", "title": "وسترن يونيون / موني جرام",
     "holder": "عبدالرحمن عادل عبده مجاهد القرشي", "number": "780141191", "enabled": True},
]
_IDS = {a["id"] for a in DEFAULT_ACCOUNTS}
_TEXT = ("title", "holder", "number")
MAX_TEXT = 120


def merged(stored: Any, stripe_enabled: bool) -> dict:
    """The full, current settings: defaults + what the admin saved."""
    stored = stored if isinstance(stored, dict) else {}
    saved = {a.get("id"): a for a in stored.get("accounts") or [] if isinstance(a, dict)}
    accounts = []
    for default in DEFAULT_ACCOUNTS:
        a = copy.deepcopy(default)
        mine = saved.get(a["id"]) or {}
        for key in _TEXT:
            value = mine.get(key)
            if isinstance(value, str) and value.strip():
                a[key] = value.strip()
        if isinstance(mine.get("enabled"), bool):
            a["enabled"] = mine["enabled"]
        accounts.append(a)
    return {
        "bank_transfer": stored.get("bank_transfer", True) is not False,
        "stripe": bool(stripe_enabled),
        "apple": stored.get("apple", True) is not False,
        "accounts": accounts,
    }


def clean_update(body: Any) -> tuple[dict, bool | None]:
    """Validate an admin update. Returns (stored part, stripe switch or None)."""
    if not isinstance(body, dict):
        raise ValueError("payment_methods must be an object")
    out: dict[str, Any] = {}
    for key in ("bank_transfer", "apple"):
        if key in body:
            if not isinstance(body[key], bool):
                raise ValueError(f"{key} must be true or false")
            out[key] = body[key]
    stripe = body.get("stripe")
    if stripe is not None and not isinstance(stripe, bool):
        raise ValueError("stripe must be true or false")
    if "accounts" in body:
        if not isinstance(body["accounts"], list):
            raise ValueError("accounts must be a list")
        accounts = []
        for a in body["accounts"]:
            if not isinstance(a, dict) or a.get("id") not in _IDS:
                raise ValueError("unknown transfer account")
            row: dict[str, Any] = {"id": a["id"]}
            for key in _TEXT:
                if key in a:
                    value = a[key]
                    if not isinstance(value, str) or not value.strip() or len(value) > MAX_TEXT:
                        raise ValueError(f"{key}: 1–{MAX_TEXT} characters")
                    row[key] = value.strip()
            if "enabled" in a:
                if not isinstance(a["enabled"], bool):
                    raise ValueError("enabled must be true or false")
                row["enabled"] = a["enabled"]
            accounts.append(row)
        out["accounts"] = accounts
    return out, stripe


def apply(stored: Any, update: dict) -> dict:
    """Merge a cleaned update into what is stored (accounts by id)."""
    base = dict(stored) if isinstance(stored, dict) else {}
    for key in ("bank_transfer", "apple"):
        if key in update:
            base[key] = update[key]
    if "accounts" in update:
        by_id = {a.get("id"): dict(a) for a in base.get("accounts") or [] if isinstance(a, dict)}
        for row in update["accounts"]:
            by_id.setdefault(row["id"], {"id": row["id"]}).update(row)
        base["accounts"] = list(by_id.values())
    return base


def bank_transfer_open(stored: Any) -> bool:
    """False only when the admin switched bank transfer off, or every
    transfer account is off."""
    m = merged(stored, False)
    return m["bank_transfer"] and any(a["enabled"] for a in m["accounts"])
