"""Completion notices waiting in the session's inbox.

A finished job or background cell whose result nobody read is announced by a
notice the host stores in the session's inbox, where it waits for a running
turn to end. Each one is watched until the session reads it: once everything
it names has been read here, it is withdrawn, so a notice never outlives the
read that satisfies it.
"""

from __future__ import annotations

import asyncio
import contextlib
from collections.abc import Awaitable, Callable

POLL = 2.0  # seconds between asking which notices the session has not read

Call = Callable[[str, dict[str, object]], Awaitable[object]]

routes: list[Notices] = []  # every route's notices, for `settle`


async def settle() -> None:
    """Withdraw now every notice whose results a cell just read, so the cell's
    own result cannot reach the session before the withdrawal does."""
    for notices in routes:
        await notices.withdraw()


class Notices:
    """The notices one route (`jobs` or `cells`) stored and still watches."""

    def __init__(self, route: str) -> None:
        self.route = route
        self.waiting: dict[str, Callable[[], bool]] = {}
        self.read = asyncio.Event()
        self.watcher: asyncio.Task[None] | None = None
        self.call: Call | None = None
        routes.append(self)

    def watch(self, call: Call, notice: object, read: Callable[[], bool]) -> None:
        """Watch the stored `notice` (its inbox id) until the session reads
        it; `read` says whether everything it names was read here."""
        if not isinstance(notice, str):
            return  # nothing was stored
        self.call = call
        self.waiting[notice] = read
        if read():
            self.read.set()
        if self.watcher is None or self.watcher.done():
            self.watcher = asyncio.get_running_loop().create_task(self._watch(call))

    def poke(self) -> None:
        """A result was read here: check the notices now, not at the next poll."""
        if self.waiting:
            self.read.set()

    async def withdraw(self) -> None:
        """Withdraw the notices whose results were all read here."""
        satisfied = [notice for notice, read in self.waiting.items() if read()]
        if not satisfied or self.call is None:
            return
        for notice in satisfied:
            self.waiting.pop(notice, None)
        with contextlib.suppress(Exception):  # a host going away keeps them
            await self.call(f"{self.route}.withdraw", {"ids": satisfied})

    async def _watch(self, call: Call) -> None:
        while self.waiting:
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.read.wait(), POLL)
            self.read.clear()
            await self.withdraw()
            if not self.waiting:
                return
            try:
                still = await call(f"{self.route}.waiting", {"ids": list(self.waiting)})
            except Exception:
                return  # the host is going away; the notices stay as stored
            unread = set(still) if isinstance(still, list) else set()
            for notice in [notice for notice in self.waiting if notice not in unread]:
                del self.waiting[notice]
