"""Catch an interrupt record outliving the cell it was for.

An interrupt that reaches a cell still queued is remembered until the cell
starts. A cell refused at the cell limit never starts, so only a check inside
a real kernel, with the queue held behind a running cell, sees whether the
record was dropped with it.
"""

import contextlib
from collections.abc import Generator
from typing import Any

from kernel_owner_support import OwnerChannel

LIMIT_ONE = """
import albedo_cells as kernel
kernel.BACKGROUND_SECONDS = 0.2
kernel.LIMITS["cell"] = 1
"""
HOLD = "import asyncio\nawait asyncio.sleep(1.5)\n"
INSPECT = "print('pending', sorted(kernel.INTERRUPTS))\n"


@contextlib.contextmanager
def ready_channel() -> Generator[OwnerChannel]:
    channel = OwnerChannel([])
    try:
        assert channel.recv()["type"] == "ready"
        yield channel
    finally:
        channel.close()


def done(channel: OwnerChannel, id: str, code: str) -> dict[str, Any]:
    channel.send({"type": "execute", "id": id, "code": code})
    return channel.wait_for(
        lambda frame: (
            frame["type"] == "done"
            and frame["id"] == id
            and frame["status"] != "backgrounded"
        )
    )


def test_an_interrupted_cell_refused_at_the_cell_limit_leaves_no_record() -> None:
    with ready_channel() as channel:
        assert done(channel, "limit", LIMIT_ONE)["status"] == "ok"
        channel.send({"type": "execute", "id": "hold", "code": HOLD})
        # The serving loop waits on "hold" until it is backgrounded, so the
        # next cell is queued, and the interrupt finds it there.
        channel.send({"type": "execute", "id": "refused", "code": "pass"})
        channel.send({"type": "interrupt", "id": "refused", "reason": "cancelled"})
        refused = channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == "refused"
        )
        assert "16 cells are still running" in refused["output"]
        wake = channel.wait_for(
            lambda frame: (
                frame["type"] == "call" and frame.get("method") == "cells.completed"
            )
        )
        channel.send(
            {"type": "reply", "id": wake["id"], "value": {"ok": True, "value": None}}
        )
        inspected = done(channel, "inspect", INSPECT)
        assert "pending []" in inspected["output"], inspected
