"""Running an MCP event subscription's filter: saving its source, rebuilding it
after a kernel restart, and deciding a batch.

`mcp` loads this with the first `set_filter` or the first batch, so a kernel
that never filters keeps none of it. The installed filters, the batches being
decided, and the deadline stay in `mcp`, which every kernel loads.
"""

import ast
import asyncio
import inspect
import textwrap
from collections.abc import Awaitable, Callable
from typing import cast

from albedo_api import Host, Record
from albedo_plugins import mcp as binding

NO_FILTER = "no filter installed in this kernel (lost after a kernel restart?)"


def source(fn: Callable[[object], object]) -> str | None:
    """Save source only when the callable can be rebuilt as a plain function."""
    if not inspect.isfunction(fn):
        return None
    if fn.__name__ == "<lambda>" or fn.__qualname__ != fn.__name__:
        return None
    if fn.__closure__ is not None:
        return None
    try:
        return textwrap.dedent(inspect.getsource(fn))
    except OSError, TypeError:
        return None


async def _lost(host: Host, id: str, reason: str) -> None:
    await host("mcp_events.filter_lost", {"id": id, "reason": reason[:500]})
    binding.filter_registry().pop(id, None)


async def _kept(fn: Callable[[object], object], events: list[object]) -> list[str]:
    """The ids of the occurrences `fn` accepts, in the batch's order."""
    keep: list[str] = []
    for ev in events:
        if not isinstance(ev, dict):
            raise TypeError(f"expected event dict, got {type(ev).__name__}")
        result = fn(Record(ev))
        if inspect.isawaitable(result):
            result = await result
        if type(result) is not bool:
            raise TypeError(f"filter returned {type(result).__name__}, not bool")
        if result:
            event_id = ev["eventId"]
            if not isinstance(event_id, str):
                raise TypeError("eventId must be str")
            keep.append(event_id)
    return keep


async def _reinstall(host: Host, id: str) -> Callable[[object], object] | None:
    """The subscription's filter rebuilt from the source the daemon saved, as
    after a kernel restart; None when it saved none. The source is what this
    session's own set_filter sent, never occurrence data, so it runs in the
    session's namespace, where the names it uses live."""
    namespace = binding.filter_namespace()
    if namespace is None:
        return None
    subs = await host("mcp_events.subscriptions", {})
    if not isinstance(subs, list):
        return None
    saved = next(
        (s.get("filter") for s in subs if isinstance(s, dict) and s.get("id") == id),
        None,
    )
    if not isinstance(saved, str):
        return None
    definition = next(
        (
            node
            for node in ast.parse(saved).body
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
        ),
        None,
    )
    if definition is None:
        return None
    scratch: dict[str, object] = {}
    exec(  # noqa: S102  # compiles user-supplied MCP event filter
        compile(saved, f"<mcp filter {id}>", "exec"), namespace, scratch
    )
    fn = scratch.get(definition.name)
    if not callable(fn):
        return None
    registry = binding.filter_registry()
    registry[id] = cast(  # noqa: AL027  # exec-rebuilt user filter callable
        "Callable[[object], object]", fn
    )
    return registry[id]


async def _within[K](call: Callable[[], Awaitable[K]]) -> K:
    """`call()` bounded by the filter deadline. The kernel's own bound also
    interrupts a synchronous filter that holds the loop; a host without one
    only cancels at an await."""
    timeout = binding.FILTER_TIMEOUT_S
    bounded = binding.filter_bounded()
    if bounded is not None:
        return await bounded(call, timeout)
    return await asyncio.wait_for(call(), timeout)


async def decide(host: Host, message: dict[str, object]) -> None:
    """Run one `mcp_event_batch` frame's occurrences through its subscription's
    filter and tell the daemon which ones to notify the agent about.

    The daemon posts a batch without waiting for an answer, so every outcome
    is a host call: `decide` with the kept ids, or `filter_lost` when the
    filter is missing (a kernel restart) or fails, which pauses the
    subscription and notifies the agent. A batch is known by its nonce, so a
    resend of one still being decided is dropped instead of run twice.
    """
    payload = message["payload"]
    if not isinstance(payload, dict):
        raise TypeError(f"expected payload dict, got {type(payload).__name__}")
    id, nonce, events = payload["id"], payload["nonce"], payload["events"]
    if (
        not isinstance(id, str)
        or not isinstance(nonce, str)
        or not isinstance(events, list)
    ):
        raise TypeError("malformed mcp_event_batch payload")
    inflight = binding.inflight_nonces()
    if nonce in inflight:
        return
    inflight.add(nonce)
    try:
        fn = binding.filter_registry().get(id)
        if fn is None:
            try:
                fn = await _within(lambda: _reinstall(host, id))
            except Exception as error:  # noqa: BLE001  # user filter rebuild boundary
                detail = str(error) or type(error).__name__
                reason = f"reinstalling the saved filter failed: {detail}"
                await _lost(host, id, reason)
                return
        if fn is None:
            await _lost(host, id, NO_FILTER)
            return
        try:
            keep = await _within(lambda: _kept(fn, events))
        except Exception as error:  # noqa: BLE001  # user filter execution boundary
            reason = f"filter failed: {str(error) or type(error).__name__}"
            await _lost(host, id, reason)
            return
        await host("mcp_events.decide", {"id": id, "nonce": nonce, "keep": keep})
    finally:
        inflight.discard(nonce)
