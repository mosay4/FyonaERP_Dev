"""Owner 09-12: an operation recorded on one phone reached the phones that
wait for it (the store's other devices, employees, linked customers and
suppliers) only when their app was opened. The relay now sends them a silent
«sync now» push."""
import asyncio
from uuid import uuid4

import pytest

from app.core import sync_wake
from app.domain.services import push_service


@pytest.fixture(autouse=True)
def _fresh():
    sync_wake.reset_for_tests()
    yield
    sync_wake.reset_for_tests()


def test_one_wake_per_account_for_a_burst():
    a, b = uuid4(), uuid4()
    assert sync_wake.due_users([a, str(b), None, a, "not-a-uuid"]) == [a, b]
    # The burst that follows is the same sync.
    assert sync_wake.due_users([a, b]) == []
    c = uuid4()
    assert sync_wake.due_users([a, c]) == [c]


def test_wake_again_after_the_window(monkeypatch):
    a = uuid4()
    now = [1000.0]
    monkeypatch.setattr(sync_wake.time, "monotonic", lambda: now[0])
    assert sync_wake.due_users([a]) == [a]
    now[0] += sync_wake.MIN_GAP_SECONDS - 1
    assert sync_wake.due_users([a]) == []
    now[0] += 2
    assert sync_wake.due_users([a]) == [a]


def test_the_push_is_silent_and_wakes_both_platforms():
    msg = push_service._wake_message("tok")
    assert msg.notification is None  # nothing on the screen
    assert msg.data == {"type": "sync_wake"}  # nothing about the operation
    assert msg.android.priority == "high"  # a closed Android app runs now
    assert msg.apns.payload.aps.content_available is True
    assert msg.apns.headers["apns-push-type"] == "background"


@pytest.mark.asyncio
async def test_wake_never_blocks_or_fails_the_request(monkeypatch):
    sent = []

    async def boom(users):
        sent.append(list(users))
        raise RuntimeError("push service down")

    monkeypatch.setattr(sync_wake, "_send", boom)
    user = uuid4()
    sync_wake.wake([user])  # returns at once
    assert sent == []
    await asyncio.sleep(0.05)
    assert sent == [[user]]
    sync_wake.wake([user])  # throttled: no second push
    await asyncio.sleep(0.05)
    assert sent == [[user]]


def test_no_tokens_or_push_disabled_sends_nothing(monkeypatch):
    assert push_service.send_wake_push([]) == {"sent": 0, "failed": 0, "invalid_tokens": []}
    monkeypatch.setattr(push_service, "is_enabled", lambda: False)
    assert push_service.send_wake_push(["tok"])["sent"] == 0
