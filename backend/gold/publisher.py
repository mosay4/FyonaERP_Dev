"""Gold market pulse → FCM topic (alerts while the app is closed).

Runs every few minutes (systemd timer). Reads the local gold service and,
only when something changed, sends ONE data-only message to the topic
``gold_market_v1``: the spot price, its status, a small FX table and new
market events. It carries market data only — no user data. Each phone
that turned a Gold alert on subscribes to the topic and decides on the
device (its own targets, its own settings) whether to show a notification.

Publish when: the price moved >= MOVE_PCT since the last pulse, a new event
appeared, or HEARTBEAT passed while the market is open. Never more often
than MIN_GAP. State is a small JSON file in the state directory.

Usage: python -m gold.publisher --state DIR --credential FILE [--dry-run]
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.request
from pathlib import Path

TOPIC = "gold_market_v1"
SERVICE = os.environ.get("GOLD_SERVICE_URL", "http://127.0.0.1:18995")
MOVE_PCT = 0.15
HEARTBEAT_S = 60 * 60
MIN_GAP_S = 4 * 60
# Currencies sent with every pulse (the app's currency list).
FX_CODES = ("SAR", "YER", "AED", "KWD", "QAR", "BHD", "OMR", "EGP", "JOD", "IQD", "SYP",
            "MAD", "TRY", "USD", "EUR", "GBP", "INR", "LBP", "DZD", "TND", "SDG", "LYD", "PKR")


def _get(path: str) -> dict:
    with urllib.request.urlopen(SERVICE + path, timeout=8) as r:  # localhost only
        body = json.loads(r.read().decode())
    return body.get("data") if isinstance(body, dict) and "data" in body else body


def decide(price: dict, events: list, state: dict, now: float) -> tuple[bool, list, str]:
    """(publish?, new events, reason) — pure, tested."""
    spot = float(price.get("spot_usd_oz") or 0)
    if spot <= 0:
        return False, [], "no_price"
    seen = set(state.get("event_ids") or [])
    fresh = [e for e in events if e.get("id") and e["id"] not in seen]
    last_spot = float(state.get("spot") or 0)
    last_at = float(state.get("at") or 0)
    if now - last_at < MIN_GAP_S and not fresh:
        return False, [], "min_gap"
    if fresh:
        return True, fresh, "events"
    if last_spot <= 0:
        return True, [], "first"
    if abs(spot - last_spot) / last_spot * 100 >= MOVE_PCT:
        return True, [], "move"
    if price.get("market") == "open" and now - last_at >= HEARTBEAT_S:
        return True, [], "heartbeat"
    return False, [], "unchanged"


def payload(price: dict, rates: dict, fresh: list) -> dict:
    """FCM data values must be strings; kept well under the 4 KB limit."""
    ev = [{"id": e["id"], "kind": e.get("kind"), "ts": e.get("ts"),
           "title": e.get("title") or {}} for e in fresh[-3:]]
    return {
        "type": "gold_tick",
        "spot_usd_oz": f"{float(price['spot_usd_oz']):.3f}",
        "status": str(price.get("status") or "stale"),
        "market": str(price.get("market") or ""),
        "ts": f"{float(price.get('ts') or time.time()):.0f}",
        "fx": json.dumps({k: round(float(v), 6) for k, v in rates.items() if k in FX_CODES},
                         separators=(",", ":")),
        "events": json.dumps(ev, ensure_ascii=False, separators=(",", ":")),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--state", required=True)
    ap.add_argument("--credential", required=True)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    state_path = Path(a.state) / "publisher.json"
    try:
        state = json.loads(state_path.read_text())
    except Exception:
        state = {}
    now = time.time()
    try:
        price = _get("/v1/price?currency=USD")
        events = (_get("/v1/events?limit=20") or {}).get("events") or []
        rates = (_get("/v1/currencies") or {}).get("rates") or {}
    except Exception as e:  # service down: nothing invented, try next run
        print(f"gold service unavailable: {type(e).__name__}", file=sys.stderr)
        return 0
    go, fresh, why = decide(price, events, state, now)
    if not go:
        print(f"skip: {why}")
        return 0
    data = payload(price, rates, fresh)

    import firebase_admin
    from firebase_admin import credentials, messaging
    if not firebase_admin._apps:
        firebase_admin.initialize_app(credentials.Certificate(a.credential))
    msg = messaging.Message(
        topic=TOPIC,
        data=data,
        android=messaging.AndroidConfig(priority="normal", ttl=30 * 60),
        apns=messaging.APNSConfig(
            headers={"apns-push-type": "background", "apns-priority": "5",
                     "apns-expiration": str(int(now) + 30 * 60)},
            payload=messaging.APNSPayload(aps=messaging.Aps(content_available=True)),
        ),
    )
    mid = messaging.send(msg, dry_run=a.dry_run)
    print(f"sent ({why}{', dry-run' if a.dry_run else ''}): {mid} spot={data['spot_usd_oz']} events={len(fresh)}")
    if not a.dry_run:
        ids = (list(state.get("event_ids") or []) + [e["id"] for e in fresh])[-200:]
        state_path.write_text(json.dumps({"spot": float(price["spot_usd_oz"]), "at": now, "event_ids": ids}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
