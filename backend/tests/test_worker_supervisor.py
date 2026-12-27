import asyncio
import logging

import pytest

from app.worker_supervisor import supervise_worker


async def test_supervisor_retries_exception_and_normal_return_with_bounded_backoff(caplog):
    calls = 0
    state = {}

    async def worker():
        nonlocal calls
        calls += 1
        if calls <= 3:
            raise RuntimeError("https://private.example/?token=secret")
        if calls == 4:
            return
        await asyncio.Event().wait()

    delays = []
    states_during_backoff = []

    async def sleep(delay):
        delays.append(delay)
        states_during_backoff.append(state["media"]["running"])
        await asyncio.sleep(0)

    with caplog.at_level(logging.ERROR):
        task = asyncio.create_task(
            supervise_worker("media", worker, state, sleep=sleep, base_delay=0.01, max_delay=0.02)
        )
        for _ in range(50):
            if calls >= 5:
                break
            await asyncio.sleep(0)
        assert calls == 5
        assert state["media"]["running"] is True
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    assert delays == [0.01, 0.02, 0.02, 0.02]
    assert states_during_backoff == [False, False, False, False]
    assert "RuntimeError" in caplog.text
    assert "private.example" not in caplog.text
    assert "secret" not in caplog.text


async def test_supervisor_cancellation_propagates_without_restart():
    calls = 0
    state = {}
    started = asyncio.Event()

    async def worker():
        nonlocal calls
        calls += 1
        started.set()
        await asyncio.Event().wait()

    task = asyncio.create_task(supervise_worker("cleanup", worker, state, base_delay=0, max_delay=0))
    await started.wait()
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert calls == 1
    assert state["cleanup"]["running"] is False
