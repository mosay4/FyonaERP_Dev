"""Background jobs run in one server process only (owner, 03-12)."""
import asyncio

import pytest

from app.core import leader
from tests.unit.test_qa_business_ledger import engine  # noqa: F401


@pytest.mark.asyncio
async def test_two_processes_one_runner_and_the_other_takes_over(engine, monkeypatch):  # noqa: F811
    monkeypatch.setattr(leader, "RETRY", 0.2)
    runs, stop = [], {"a": asyncio.Event(), "b": asyncio.Event()}

    def job(who):
        async def run():
            runs.append(who)
            await stop[who].wait()
        return run

    a = asyncio.create_task(leader.run_exclusive("test-job", job("a"), engine=engine))
    await asyncio.sleep(0.3)
    b = asyncio.create_task(leader.run_exclusive("test-job", job("b"), engine=engine))
    await asyncio.sleep(0.6)
    assert runs == ["a"], "the second process waits while the first holds the job"
    stop["a"].set()  # the first one ends (or dies): its lock is released
    await asyncio.wait_for(a, 3)
    await asyncio.sleep(0.6)
    assert runs == ["a", "b"]
    stop["b"].set()
    await asyncio.wait_for(b, 3)
