"""Cancellation handling for browser processes, connections and pages."""

import asyncio
from collections.abc import Coroutine


async def finish_cleanup[T](
    operation: asyncio.Task[T] | Coroutine[object, object, T],
) -> T:
    """Finish bounded cleanup before propagating a caller's (even repeated) cancel."""
    task = (
        operation
        if isinstance(operation, asyncio.Task)
        else asyncio.create_task(operation)
    )
    interrupted = False
    while True:
        try:
            result = await asyncio.shield(task)
            break
        except asyncio.CancelledError:
            if task.cancelled():
                raise
            interrupted = True
            if task.done():
                # Retrieve exceptions too, rather than abandoning a finished task.
                result = task.result()
                break
    if interrupted:
        raise asyncio.CancelledError
    return result
