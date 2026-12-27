from __future__ import annotations

import asyncio
import logging
import traceback
from collections.abc import Awaitable, Callable
from typing import Any

logger = logging.getLogger(__name__)


async def supervise_worker(
    name: str,
    worker: Callable[[], Awaitable[Any]],
    states: dict[str, dict[str, bool]],
    *,
    sleep: Callable[[float], Awaitable[Any]] = asyncio.sleep,
    base_delay: float = 1.0,
    max_delay: float = 60.0,
) -> None:
    """Keep a worker loop alive, reporting real execution state without exception messages."""
    delay = max(0.0, base_delay)
    ceiling = max(delay, max_delay)
    state = states.setdefault(name, {"running": False})
    try:
        while True:
            state["running"] = True
            try:
                await worker()
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                # Exception messages can contain signed URLs, credentials, or provider bodies.
                frames = "".join(
                    f'  File "{frame.filename}", line {frame.lineno}, in {frame.name}\n'
                    for frame in traceback.extract_tb(exc.__traceback__)
                )
                logger.error("Worker %s failed (%s); restarting.\n%s", name, type(exc).__name__, frames)
            else:
                logger.error("Worker %s returned unexpectedly; restarting.", name)
            finally:
                state["running"] = False
            await sleep(delay)
            delay = min(ceiling, max(delay * 2, base_delay))
    finally:
        state["running"] = False
