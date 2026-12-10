"""The monitor asks /health/ready every 2 seconds: it must stay light."""

import asyncio

import pytest

from app.api.v1 import health


class _Conn:
    def __init__(self, log, delay):
        self.log, self.delay = log, delay

    async def __aenter__(self):
        self.log.append("pooled")
        return self

    async def __aexit__(self, *a):
        return False

    async def execute(self, statement):
        self.log.append(str(statement))
        await asyncio.sleep(self.delay)


class _Engine:
    def __init__(self, delay=0.0):
        self.log, self.delay = [], delay

    def connect(self):
        return _Conn(self.log, self.delay)


@pytest.mark.asyncio
async def test_database_check_is_one_select_on_a_pooled_connection(monkeypatch):
    engine = _Engine()
    monkeypatch.setattr(health, "engine", engine)
    assert await health._check_db() == ("database", "ok")
    assert engine.log == ["pooled", "SELECT 1"]


@pytest.mark.asyncio
async def test_database_check_gives_up_quickly_on_a_stuck_database(monkeypatch):
    monkeypatch.setattr(health, "engine", _Engine(delay=5))
    monkeypatch.setattr(health, "_DB_PING_SECONDS", 0.05)
    name, state = await health._check_db()
    assert name == "database" and state.startswith("error: timeout")
