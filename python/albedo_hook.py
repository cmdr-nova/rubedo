"""Calls made inside a cell, reported to the session's hooks
(robot-docs/hooks.md): before one runs, when a hook may refuse it or rewrite
its arguments, and once it has finished. The kernel loads this module only
while some extension hooks the session."""

import functools
import inspect
import json
import secrets
import time
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Protocol, cast

import albedo_trace
from albedo_api import Host, PythonApi


class _ReportedWrapper(Protocol):
    def __call__[**P, R](self, method: Callable[P, R]) -> Callable[P, R]: ...


# The most of a call's output hooks are told; a screenshot need not cross.
OUTPUT_LIMIT = 65_536

host: Host | None = None
host_now: Callable[[str, dict[str, object]], object] | None = None
# The session's own hooks, which the hooks binding sets: given the event, what
# its matchers test and its input, they answer a verdict. A call a cell makes
# holds the loop the daemon would reach them through, so they run here.
local: Callable[[str, str, dict[str, object]], dict[str, object]] | None = None
# What hooks.json's matchers call the calls a cell makes, as the hooks
# extension names them.
TOOL_NAMES = {"run": "Bash", "files.edit": "Edit", "files.write": "Write"}


def setup(api: PythonApi) -> dict[str, object]:
    global host, host_now
    host, host_now = api.host, api.host_now
    return {}


def now_ms() -> int:
    return time.time_ns() // 1_000_000


def as_json(value: object) -> str:
    return json.dumps(value, default=str)


class Call:
    """One reported call. `arguments` are what to run it with once the hooks
    answered; a refusal raises PermissionError. Hooks that cannot be reached
    fail open."""

    def __init__(self, name: str, arguments: dict[str, object]) -> None:
        cell = getattr(albedo_trace.current(), "id", None)
        self.started = now_ms()
        self.arguments = arguments
        self.call: dict[str, object] = {
            "id": secrets.token_hex(16),
            "name": name,
            "arguments": as_json(arguments),
            # Never None, which marks the model's own tool calls.
            "within": cell.rsplit("/", 1)[-1] if isinstance(cell, str) else "",
        }

    def asked(self, answer: dict[str, object]) -> Call:
        for line in said(answer):
            print(line)
        if answer.get("block"):
            raise PermissionError(f"blocked by a hook: {answer['block']}")
        rewritten = answer.get("arguments")
        if isinstance(rewritten, str):
            self.call["arguments"] = rewritten
            self.arguments = json.loads(rewritten)
        return self

    def outcome(self, output: str) -> dict[str, object]:
        return {
            "call": self.call,
            "output": output[:OUTPUT_LIMIT],
            "started_ms": self.started,
            "finished_ms": now_ms(),
        }

    def locally(self, event: str, output: str | None = None) -> dict[str, object]:
        """What the session's own hooks say about this call."""
        if local is None:
            return {}
        name = str(self.call["name"])
        tool = TOOL_NAMES.get(name, name)
        fields: dict[str, object] = {
            "cwd": str(Path.cwd()),
            "hook_event_name": event,
            "tool_name": tool,
            "tool_input": self.arguments,
            "tool_use_id": self.call["id"],
        }
        if output is not None:
            fields["tool_response"] = output[:OUTPUT_LIMIT]
        return local(event, tool, fields)

    def changed(self, given: dict[str, object]) -> dict[str, object]:
        """`given` with each value a hook rewrote, so an unchanged argument
        keeps its own type (a page node, say) rather than its JSON."""
        return {
            key: self.arguments[key]
            if key in self.arguments and as_json(self.arguments[key]) != as_json(value)
            else value
            for key, value in given.items()
        }


def said(answer: dict[str, object], *, after: bool = False) -> list[str]:
    lines: list[str] = []
    for key in ("notes", "context"):
        items = answer.get(key)
        if isinstance(items, list):
            lines.extend(str(text) for text in items)
    if after and answer.get("block"):
        lines.append(f"a hook objected: {answer['block']}")
    return lines


def ask_now(method: str, args: dict[str, object]) -> dict[str, object]:
    if host_now is None:
        return {}
    try:
        answer = host_now(method, args)
    except Exception as error:  # noqa: BLE001 -- sync host hook calls fail open with a note
        return {"notes": [f"hooks failed open: {error}"]}
    return answer if isinstance(answer, dict) else {}


async def ask(method: str, args: dict[str, object]) -> dict[str, object]:
    if host is None:
        return {}
    try:
        answer = await host(method, args)
    except Exception as error:  # noqa: BLE001 -- async host hook calls fail open with a note
        return {"notes": [f"hooks failed open: {error}"]}
    return answer if isinstance(answer, dict) else {}


def before(name: str, arguments: dict[str, object]) -> Call:
    """Asks the hooks before `name` runs, from synchronous code."""
    call = Call(name, arguments)
    call.asked(call.locally("PreToolUse"))
    return call.asked(ask_now("hook.call", call.call))


def after(call: Call, output: str) -> list[str]:
    """Reports the outcome; answers the lines the hooks said about it."""
    return [
        *said(call.locally("PostToolUse", output), after=True),
        *said(ask_now("hook.called", call.outcome(output)), after=True),
    ]


async def after_async(call: Call, output: str) -> list[str]:
    """`after`, for async code."""
    return [
        *said(call.locally("PostToolUse", output), after=True),
        *said(await ask("hook.called", call.outcome(output)), after=True),
    ]


async def job_ended(call: Call, exit_code: int | None, *, timed_out: bool) -> str:
    """Reports a finished job; answers what the hooks said, for its output."""
    outcome = as_json({"exit_code": exit_code, "timed_out": timed_out})
    return "".join(f"{line}\n" for line in await after_async(call, outcome))


async def around[Result](
    name: str,
    arguments: dict[str, object],
    run: Callable[[dict[str, object]], Awaitable[Result]],
) -> Result:
    """Runs `run` on the arguments the hooks left, reporting it before and
    after; for async calls."""
    call = Call(name, arguments)
    call.asked(call.locally("PreToolUse"))
    call.asked(await ask("hook.call", call.call))
    try:
        result = await run(call.changed(arguments))
    except Exception as error:
        await after_async(call, f"{type(error).__name__}: {error}")
        raise
    for line in await after_async(call, str(result)):
        print(line)
    return result


def _bind_hook_args(
    signature: inspect.Signature,
    fields: dict[str, str],
    args: tuple[object, ...],
    kwargs: dict[str, object],
) -> tuple[inspect.BoundArguments, dict[str, object]]:
    bound = signature.bind(*args, **kwargs)
    bound.apply_defaults()
    given = {field: bound.arguments[key] for key, field in fields.items()}
    return bound, given


def _rebind_hook_args(
    bound: inspect.BoundArguments,
    fields: dict[str, str],
    kept: dict[str, object],
) -> None:
    for key, field in fields.items():
        bound.arguments[key] = kept[field]


def _wrap_reported_async[**P](
    name: str,
    fields: dict[str, str],
    signature: inspect.Signature,
    method: Callable[P, Awaitable[object]],
) -> Callable[P, Awaitable[object]]:
    @functools.wraps(method)
    async def call_async(*args: object, **kwargs: object) -> object:
        arguments, given = _bind_hook_args(signature, fields, args, kwargs)

        async def run(kept: dict[str, object]) -> object:
            _rebind_hook_args(arguments, fields, kept)
            return await method(*arguments.args, **arguments.kwargs)

        return await around(name, given, run)

    return cast("Callable[P, Awaitable[object]]", call_async)  # noqa: AL027 -- decorator wrapper preserves signature.


def _wrap_reported_sync[**P, R](
    name: str,
    fields: dict[str, str],
    signature: inspect.Signature,
    method: Callable[P, R],
) -> Callable[P, R]:
    @functools.wraps(method)
    def call(*args: object, **kwargs: object) -> object:
        arguments, given = _bind_hook_args(signature, fields, args, kwargs)
        hooked = before(name, given)
        _rebind_hook_args(arguments, fields, hooked.changed(given))
        try:
            result = method(*arguments.args, **arguments.kwargs)
        except Exception as error:
            after(hooked, f"{type(error).__name__}: {error}")
            raise
        for line in after(hooked, str(result)):
            print(line)
        return result

    return cast("Callable[P, R]", call)  # noqa: AL027 -- decorator wrapper preserves signature.


def reported(name: str, fields: dict[str, str]) -> _ReportedWrapper:
    """Reports each call of a method, sync or async, as `name`: its
    parameters renamed by `fields` are the hook arguments, and it runs with
    the values the hooks left."""

    def wrap[**P, R](method: Callable[P, R]) -> Callable[P, R]:
        signature = inspect.signature(method)
        if inspect.iscoroutinefunction(method):
            wrapped = _wrap_reported_async(name, fields, signature, method)
            return cast("Callable[P, R]", wrapped)  # noqa: AL027 -- decorator wrapper preserves signature.
        return _wrap_reported_sync(name, fields, signature, method)

    return wrap
