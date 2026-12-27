from __future__ import annotations

import asyncio
import logging
import shutil
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path

from .db import Database
from .media import MediaWorker
from .overview import OverviewWorker

logger = logging.getLogger(__name__)


def utc_now() -> datetime:
    return datetime.now(UTC)


def remove_directory(directory: Path) -> None:
    # The managed item directory is the complete cache boundary. Never touch import originals.
    if directory.is_symlink():
        directory.unlink()
    elif directory.exists():
        shutil.rmtree(directory)


class QueueCleanup:
    """Own manual removal and durable watch-based expiry for managed queue data only."""

    interval_seconds = 60

    def __init__(
        self,
        db: Database,
        media: MediaWorker,
        overviews: OverviewWorker,
        *,
        clock: Callable[[], datetime] = utc_now,
    ):
        self.db, self.media, self.overviews = db, media, overviews
        self.clock = clock
        self.event = asyncio.Event()
        self.lock = asyncio.Lock()

    async def remove(self, item_id: str) -> bool:
        async with self.lock:
            item = self.db.get(item_id)
            if item is None:
                return False
            self.db.require_storage()
            # A worker must not claim pending work while cancellation awaits another active child.
            self.db.removing_ids.add(item_id)
            try:
                await self.media.cancel(item_id)
                await self.overviews.cancel(item_id)
                self.db.require_storage()
                directory = self.db.media_root / item["id"]
                # Slow filesystem deletion must not stall playback/API traffic.
                # A thread cannot be canceled: keep the claim exclusion and lock
                # until it finishes, even if this request/service is canceled.
                def remove_media_directory() -> None:
                    self.db.require_storage()
                    remove_directory(directory)

                removal = asyncio.create_task(asyncio.to_thread(remove_media_directory))
                cancelled = False
                while not removal.done():
                    try:
                        await asyncio.shield(removal)
                    except asyncio.CancelledError:
                        cancelled = True
                removal.result()
                self.db.require_storage()
                # Keep the durable row/deadline when file removal fails, so the next sweep can retry.
                self.db.remove(item_id)
                if cancelled:
                    raise asyncio.CancelledError
                return True
            finally:
                self.db.removing_ids.discard(item_id)

    async def sweep(self) -> None:
        for item in self.db.due_for_removal(self.clock()):
            try:
                await self.remove(item["id"])
            except Exception:
                # Provider/source data and paths may contain private information; omit exception details.
                logger.error("Automatic queue cleanup failed; it will retry on the next sweep")

    async def run(self) -> None:
        while True:
            self.event.clear()
            await self.sweep()
            try:
                await asyncio.wait_for(self.event.wait(), timeout=self.interval_seconds)
            except TimeoutError:
                pass
