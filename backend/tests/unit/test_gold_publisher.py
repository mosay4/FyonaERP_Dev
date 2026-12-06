"""Gold market pulse: publish only when something changed; market data only."""
import json

from gold.publisher import MIN_GAP_S, decide, payload

P = {"spot_usd_oz": 3800.0, "status": "live", "market": "open", "ts": 1000}


def test_first_pulse_publishes():
    assert decide(P, [], {}, 10_000)[0] is True


def test_small_move_waits_then_heartbeat():
    st = {"spot": 3800.0, "at": 10_000}
    assert decide({**P, "spot_usd_oz": 3801.0}, [], st, 10_000 + MIN_GAP_S + 1)[0] is False
    assert decide({**P, "spot_usd_oz": 3801.0}, [], st, 10_000 + 3601)[2] == "heartbeat"
    # market closed: no heartbeat
    assert decide({**P, "market": "closed"}, [], st, 10_000 + 7200)[0] is False


def test_move_and_min_gap():
    st = {"spot": 3800.0, "at": 10_000}
    big = {**P, "spot_usd_oz": 3800 * 1.002}
    assert decide(big, [], st, 10_000 + 30)[0] is False  # too soon
    assert decide(big, [], st, 10_000 + MIN_GAP_S + 1)[2] == "move"


def test_new_events_once():
    ev = [{"id": "e1", "kind": "opportunity", "title": {"ar": "فرصة", "en": "Opp"}}]
    go, fresh, why = decide(P, ev, {"spot": 3800.0, "at": 10_000}, 10_010)
    assert go and why == "events" and [e["id"] for e in fresh] == ["e1"]
    assert decide(P, ev, {"spot": 3800.0, "at": 10_000, "event_ids": ["e1"]}, 10_010)[0] is False


def test_payload_strings_small_no_user_data():
    d = payload(P, {"SAR": 3.75, "XYZ": 9, "EUR": 0.9}, [{"id": "e1", "kind": "risk_up", "title": {"ar": "س"}}])
    assert all(isinstance(v, str) for v in d.values())
    assert set(json.loads(d["fx"])) == {"SAR", "EUR"}
    assert len(json.dumps(d).encode()) < 3000
    assert set(d) == {"type", "spot_usd_oz", "status", "market", "ts", "fx", "events"}
