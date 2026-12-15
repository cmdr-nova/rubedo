import ast
import asyncio
import base64
import builtins
import codecs
import collections
import contextlib
import contextvars
import dataclasses
import faulthandler
import importlib
import inspect
import io
import json
import linecache
import os
import pathlib
import re
import reprlib
import secrets
import select
import signal
import sys
import threading
import time
import traceback
import warnings
import weakref
from collections.abc import (
    Awaitable,
    Callable,
    Coroutine,
    Iterable,
    Iterator,
    Sequence,
)
from types import CodeType, FrameType, ModuleType
from typing import NamedTuple, NoReturn, override
lazy import shutil
lazy import tempfile

import albedo_alarms
import albedo_api
import albedo_bundle
import albedo_capture
import albedo_link
import albedo_memory
import albedo_notices
import albedo_output
import albedo_proc
import albedo_quiescence
import albedo_shell
import albedo_spill
import albedo_state
import albedo_trace
from albedo_capture import CELL_PREVIEW, MAX_CLIP_BYTES, PREVIEW, Capture
from albedo_protocol import parse_incoming
from albedo_values import Unencodable, decode, encode

CLEANUP_DEADLINE = (
    1.5  # seconds: plugins must finish cleanup inside the supervisor's patience
)
LIMITS = {"cell": 16, "job": 64, "native": 1}  # retained captures per kind
MAX_JOB_SOURCE = 16_384
CELL: contextvars.ContextVar[Capture | None] = contextvars.ContextVar(
    "cell", default=None
)
WATCH_INTERVAL = 1.0  # seconds between a detached kernel's lifetime checks
FIRST_ATTACH_GRACE = 60.0  # seconds a detached kernel waits for its first attach
LOOP = asyncio.new_event_loop()
asyncio.set_event_loop(LOOP)

albedo_proc.reap_stopped_safely(LOOP)
QUEUE: asyncio.Queue[albedo_api.Execute | albedo_api.State] = asyncio.Queue()
PENDING: dict[str, asyncio.Future[albedo_api.HostReply]] = {}
# Host calls a synchronous API waits for; the reader thread hands their reply
# over directly, since the loop it would go through is the one waiting.
WAITING: dict[str, tuple[threading.Event, list[albedo_api.HostReply]]] = {}
HOST_NOW_TIMEOUT = 30.0
HOST_SLOTS = asyncio.Semaphore(32)
OWNER_CALLS = asyncio.Semaphore(32)  # concurrent tool calls from the connection owner
OWNER_TASKS: dict[str, asyncio.Task[object]] = {}  # interruptable by invoke id
LIVE: collections.OrderedDict[str, object] = (
    collections.OrderedDict()
)  # remote references
LIVE_LIMIT = 64  # live references retained for the owner; LRU beyond that
PENDING_OBJECTS: collections.OrderedDict[str, asyncio.Future[tuple[bool, object]]] = (
    collections.OrderedDict()
)
MIRROR_INTERVAL = 0.15  # seconds between output-tail mirror frames while data flows
MIRROR_TAIL = PREVIEW  # the same bounded tail window as a local job
BACKGROUND_SECONDS = max(
    0.01, float(os.environ.get("ALBEDO_CELL_BACKGROUND_SECONDS", "60"))
)
CELL_TASKS: dict[str, asyncio.Task[dict[str, object]]] = {}
CELL_CAPTURES: dict[str, Capture] = {}
CELL_STARTS: dict[
    str, tuple[int, float]
] = {}  # (footprint, monotonic) as each running cell began
BACKGROUNDED: dict[str, dict[str, object]] = {}
BACKGROUNDED_LOCK = threading.Lock()
BACKGROUND_RESULTS: dict[str, dict[str, object]] = {}
# Running cells by id, each with how to claim it after a daemon restart: its
# done frame, after backgrounding it if it still runs (`claim_reply`).
CLAIMS: dict[str, Callable[[], dict[str, object]]] = {}
READ_CELLS: set[str] = set()
CELL_NOTICES = albedo_notices.Notices("cells")
NOTICED: set[str] = set()  # cells a stored notice names whose result is unread
ARCHIVES: collections.OrderedDict[str, Capture] = collections.OrderedDict()
# Finished executions by cell id: a replayed execute answers with its result
# instead of running the cell twice. Queued or running ones are in EXECUTING.
FINISHED: collections.OrderedDict[str, dict[str, object]] = collections.OrderedDict()
FINISHED_LIMIT = 16
# Base64 image text kept across finished results; older results drop theirs first.
FINISHED_IMAGE_BYTES = 8 * 1024 * 1024
EXECUTING: set[str] = set()
# Interrupts that arrived while their cell was still queued, by cell id.
INTERRUPTS: dict[str, str] = {}
RESOURCE_OWNERS: list[Callable[[], bool]] = []
# Tasks whose bounded() deadline passed: SIGINT interrupts the one holding the
# loop, as it interrupts a cell.
EXPIRED_TASKS: set[asyncio.Task[object]] = set()
# Plugins naming the jobs a cell started that still run, for cells.cancel.
CELL_JOBS: list[Callable[[str], list[tuple[str, str]]]] = []
# Plugins' own saved state (the run plugin's job book), by plugin name.
STATE_HOOKS: dict[str, tuple[albedo_api.SaveState, albedo_api.RestoreState]] = {}


class SavedSnapshot(NamedTuple):
    path: str
    changes: int
    identity: tuple[int, int]
    report: dict[str, object]


@dataclasses.dataclass
class _State:
    link: albedo_link.StdioLink | albedo_link.SocketLink | None = None
    run_dir: str | None = None  # a detached kernel's run directory, None over stdio
    cell_announcer: asyncio.Task[None] | None = None
    interrupt_capture: Capture | None = None
    quiescence: albedo_quiescence.Quiescence | None = None
    last_work: tuple[int, bool, bool, tuple[tuple[str, str, int], ...]] | None = None
    # Bumped by every message that may change what a snapshot writes: anything the
    # owner sends but a snapshot, a read, or an interrupt (whose cell already
    # counted), and every job start and end. A snapshot at an unchanged count, to
    # an unchanged file, answers with the last one.
    changes: int = 0
    saved: SavedSnapshot | None = None
    native: Capture = dataclasses.field(
        default_factory=lambda: Capture("native", "native")
    )
    native_fd: int = -1
    death_fd: int | None = None
    shutting_down: bool = False
    recheck: asyncio.TimerHandle | None = None


STATE = _State()


def _link() -> albedo_link.StdioLink | albedo_link.SocketLink:
    assert STATE.link is not None
    return STATE.link


UNCHANGING = frozenset(
    {"snapshot", "interrupt", "introspect", "job_list", "job_read", "event"}
)
READY = threading.Event()


def _cannot_assign_tool(name: str) -> str:
    return f"cannot assign to kernel tool {name!r}; choose another variable name"


def _cannot_delete_tool(name: str) -> str:
    return f"cannot delete kernel tool {name!r}"


class Namespace(albedo_state.LazyNamespace):
    """The cell global namespace; tool bindings stay locked once plugins load."""

    def __init__(self, initial: dict[str, object]) -> None:
        super().__init__(initial)
        self.protected: set[str] = set()

    @override
    def __setitem__(self, key: str, value: object) -> None:
        if key in self.protected and value is not dict.get(self, key):
            raise albedo_shell.Refused(_cannot_assign_tool(key))
        if not self.pending and not self.failures:
            dict.__setitem__(self, key, value)
        else:
            super().__setitem__(key, value)

    @override
    def __delitem__(self, key: str) -> None:
        if key in self.protected:
            raise albedo_shell.Refused(_cannot_delete_tool(key))
        super().__delitem__(key)

    @override
    def pop(self, key: object, *default: object) -> object:
        if not isinstance(key, str):
            if len(default) > 1:
                raise TypeError(
                    f"pop expected at most 2 arguments, got {1 + len(default)}"
                )
            if default:
                return default[0]
            raise KeyError(key)
        if key in self.protected:
            raise albedo_shell.Refused(_cannot_delete_tool(key))
        if key in self.pending:
            self[key]
        return super().pop(key, *default)

    @override
    def popitem(self) -> tuple[str, object]:
        for key in reversed(list(self)):
            if key not in self.protected:
                value = self[key]
                del self[key]
                return key, value
        raise KeyError("popitem(): dictionary is empty")

    @override
    def setdefault(self, key: str, default: object = None) -> object:
        if key in self:
            return self[key]
        self[key] = default
        return default

    @override
    def update(self, *other: object, **kwargs: object) -> None:  # type: ignore[override]
        for key, value in dict(*other, **kwargs).items():
            self[key] = value

    @override
    def __ior__(self, other: object) -> Namespace:  # type: ignore[override]
        self.update(other)
        return self

    @override
    def clear(self) -> None:
        for key in list(self):
            if key not in self.protected and key not in INJECTED:
                del self[key]


NAMESPACE = Namespace({"__name__": "__main__"})
DEFINITIONS: collections.OrderedDict[str, str] = collections.OrderedDict()
# Dotted imports can have several replay entries for one Python binding.
DEFINITION_ALIASES: dict[str, set[str]] = {}
CLEANUP: list[albedo_api.Cleanup] = []
STOP_HANDLERS: list[Callable[[str], Awaitable[dict[str, object] | None]]] = []
JOB_VIEWS: list[
    Callable[
        [dict[str, object]],
        dict[str, object] | None | Awaitable[dict[str, object] | None],
    ]
] = []
BACKGROUND_TASKS: set[asyncio.Task[None]] = set()


def _spawn_task(coro: Coroutine[object, object, None]) -> asyncio.Task[None]:
    task = LOOP.create_task(coro)
    BACKGROUND_TASKS.add(task)
    task.add_done_callback(BACKGROUND_TASKS.discard)
    return task


# Plugins' handlers for daemon events, by the event name they registered for.
EVENT_HANDLERS: dict[str, list[Callable[[dict[str, object]], Awaitable[None]]]] = {}
HANDLES: list[type[object]] = [asyncio.Task]
REPR = reprlib.Repr()
REPR.maxstring = REPR.maxother = 4000
REPR.maxdict = REPR.maxlist = REPR.maxtuple = 50


def forget_output(id: str) -> None:
    ARCHIVES.pop(id, None)
    READ_WATCHERS.pop(id, None)
    with BACKGROUNDED_LOCK:
        BACKGROUNDED.pop(id, None)


def show(value: object) -> str:
    return (
        REPR.repr(value)
        .encode("utf-8", errors="replace")[:PREVIEW]
        .decode("utf-8", errors="ignore")
    )


def send(value: dict[str, object]) -> None:
    if value.get("type") in ("job_start", "job", "jobs"):
        STATE.changes += 1
    _link().send(value)


async def cleanup() -> None:
    """Run plugin cleanup; a callback may return an awaitable to clean up
    asynchronously."""
    for close in reversed(CLEANUP):
        try:
            result = close()
            if inspect.isawaitable(result):
                await result
        except BaseException as error:  # noqa: BLE001 -- one cleanup callback failure must not skip remaining callbacks
            # a disconnected owner must not prevent other cleanup callbacks
            with contextlib.suppress(OSError, ValueError):
                send(
                    {
                        "type": "cleanup",
                        "module": getattr(close, "__module__", "plugin"),
                        "failures": [f"{type(error).__name__}: {error}"],
                    }
                )


def record_death(reason: str) -> None:
    if STATE.death_fd is not None:
        with contextlib.suppress(OSError):
            _ = os.write(
                STATE.death_fd, (reason.strip() + "\n").encode("utf-8", "replace")
            )


def fatal_signal(signum: int, _frame: FrameType | None) -> None:
    if STATE.shutting_down:
        return
    try:
        name = signal.Signals(signum).name
    except ValueError:
        name = f"signal {signum}"
    record_death(f"received {name}")
    if STATE.run_dir is not None:
        with contextlib.suppress(OSError):
            (pathlib.Path(STATE.run_dir) / "kernel.sock").unlink()
    os.killpg(os.getpid(), signal.SIGKILL)


def die() -> None:
    """Leave the session: clean up while the loop can still run it, then kill our group.

    Called from the reader thread and from the main thread, never from a loop
    callback, so cleanup may await without deadlocking the interpreter.
    """
    STATE.shutting_down = True
    failure = None
    try:
        if LOOP.is_running():
            asyncio.run_coroutine_threadsafe(cleanup(), LOOP).result(CLEANUP_DEADLINE)
        else:
            LOOP.run_until_complete(asyncio.wait_for(cleanup(), CLEANUP_DEADLINE))
    except TimeoutError:
        # cleanup() catches each callback's own errors, so this is the
        # deadline: a callback ran long, or a cell held the loop throughout.
        failure = f"plugin cleanup did not finish within {CLEANUP_DEADLINE} s"
    except BaseException as error:  # noqa: BLE001 -- report any cleanup failure to owner before shutdown
        failure = f"{type(error).__name__}: {error}"
    if failure is not None:
        # the owner disconnected; it independently tracks our groups
        with contextlib.suppress(OSError, ValueError):
            send(
                {
                    "type": "cleanup",
                    "module": "kernel",
                    "failures": [f"cleanup incomplete: {failure}"],
                }
            )
    if STATE.run_dir is not None:
        # No socket left behind: an attach from now on learns we are gone.
        shutil.rmtree(STATE.run_dir, ignore_errors=True)
    # The interpreter and its subprocesses own a separate process group.
    os.killpg(os.getpid(), signal.SIGKILL)


def receive(frame: object) -> None:
    """Act on one frame from the owner, on the link's reader thread."""
    try:
        message = parse_incoming(frame)
    except ValueError:
        die()
        return
    if message["type"] == "shutdown":
        die()
    elif message["type"] == "hook_scope":
        link = STATE.link
        ok = isinstance(link, albedo_link.SocketLink) and link.configure_hooks(
            message["epoch"], message["names"]
        )
        send({"type": "hook_scope", "id": message["id"], "ok": ok})
    elif message["type"] == "interrupt":
        capture = CELL_CAPTURES.get(message["id"])
        if capture is not None:
            STATE.interrupt_capture = capture
            capture.interruption = message.get("reason", "cancelled")
            os.kill(os.getpid(), signal.SIGINT)
            _ = LOOP.call_soon_threadsafe(interrupt_queued, message)
        else:
            # The loop takes it after the execute it may name, not started yet.
            _ = LOOP.call_soon_threadsafe(deliver, message)
    elif message["type"] == "reply" and message["id"] in WAITING:
        arrived, answer = WAITING[message["id"]]
        answer.append(message["value"])
        arrived.set()
    elif message["type"] == "cell_claim":
        # off the loop, which a cell's code may hold, and off this reader, which
        # must keep reading while the claim's clips go out.
        threading.Thread(target=answer_claim, args=(message,), daemon=True).start()
    else:
        _ = LOOP.call_soon_threadsafe(deliver, message)


def answer_claim(message: albedo_api.CellClaim) -> None:
    reply = claim_reply(message)
    done = reply.get("done")
    if isinstance(done, dict):
        resend_clips(done)
    send(reply)


def claim_reply(message: albedo_api.CellClaim) -> dict[str, object]:
    """A restarted daemon's question about a cell whose call it lost: its
    result, or a backgrounded one that wakes the session when it ends."""
    reply: dict[str, object] = {"type": "cell_claim", "id": message["id"], "ok": True}
    # The claim first: a cell leaves CLAIMS only once FINISHED has it.
    claim = CLAIMS.get(message["cell"])
    done = claim() if claim is not None else FINISHED.get(message["cell"])
    if done is not None:
        reply["done"] = done
    return reply


def reader() -> None:
    try:  # noqa: SIM105
        _link().serve(receive)
    except Exception:  # noqa: BLE001, S110 -- any link serve failure exits through die()
        pass
    die()


def watch() -> None:
    """A detached kernel ends itself: when its run directory is gone (its home
    was removed), or when nothing attached for the grace period and no job or
    cell is still running."""
    link = STATE.link
    run_dir = STATE.run_dir
    assert isinstance(link, albedo_link.SocketLink) and run_dir is not None
    while True:
        time.sleep(WATCH_INTERVAL)
        if not pathlib.Path(run_dir).is_dir():
            die()
        busy = bool(CELL_TASKS) or not QUEUE.empty() or link.jobs.live() > 0
        if not busy and link.idle_for() > link.grace:
            die()


def _interrupt_over_threshold_cells(
    used: int, now: float, unblocked: set[int], *, stopping: bool, told: float
) -> tuple[bool, float]:
    for id, (start, began) in list(CELL_STARTS.items()):
        if now - began < albedo_memory.INTERVAL:
            continue
        capture = CELL_CAPTURES.get(id)
        if capture is None or capture.interruption == "memory":
            continue  # already told; it is unwinding
        if used > albedo_memory.threshold(start):
            if not stopping:
                told = now
                unblocked.clear()
                ENDED_WAITS[:] = 0, 0
            stopping = True
            receive({"type": "interrupt", "id": id, "reason": "memory"})
    return stopping, told


def _check_memory_sample(
    unblocked: set[int], *, stopping: bool, told: float
) -> tuple[bool, float] | None:
    used = albedo_memory.footprint()
    if used is None:
        return None
    now = time.monotonic()
    stopping, told = _interrupt_over_threshold_cells(
        used, now, unblocked, stopping=stopping, told=told
    )
    if stopping:
        over = used > albedo_memory.LIMIT
        stopping = over and stop_cell_threads() > 0
    if stopping and now - told >= albedo_memory.STOP_WAIT:
        link = STATE.link
        ENDED_WAITS[0] += albedo_memory.unblock_cell_threads(
            unblocked,
            link.resources()[1] if isinstance(link, albedo_link.SocketLink) else (),
        )
    return stopping, told


def guard_memory() -> None:
    """Interrupts every running cell once the kernel's footprint passes its
    threshold (albedo_memory), so a runaway cell ends instead of the kernel.
    A thread, like the deadline timer: a synchronous cell holds the loop.

    Cancelling a cell does not stop the threads it started, so each sample
    past the cap also stops every thread still running cell code, until none
    is left or the kernel is back under its cap.

    The stop reaches a thread only between bytecodes. One still there
    STOP_WAIT after the interrupt is blocked, so from then on the guard also
    shuts down the sockets such threads wait on. It does that here because
    the interrupted cell's own thread may be waiting for them, as
    `with ThreadPoolExecutor()` does on its way out."""
    stopping = False
    told = 0.0  # when the interrupt that began this round of stopping was sent
    unblocked: set[int] = set()
    while True:
        time.sleep(albedo_memory.INTERVAL)
        if not CELL_STARTS and not stopping:
            continue
        try:
            sample = _check_memory_sample(unblocked, stopping=stopping, told=told)
        except Exception:  # noqa: BLE001, S112 -- retry sampling if memory probe fails under pressure
            continue  # an allocation failed at the limit: sample again
        if sample is None:
            return
        stopping, told = sample


# Plugins' coroutines for each attach of a daemon (api.on_attach).
ATTACH_HOOKS: list[Callable[[], Awaitable[None]]] = []


def attached() -> None:
    """Starts the plugins' attach hooks on the loop; called on the link's thread."""

    async def run(hook: Callable[[], Awaitable[None]]) -> None:
        with contextlib.suppress(Exception):  # noqa: AL010 -- isolate failing attach hooks
            await hook()

    def start() -> None:
        for hook in list(ATTACH_HOOKS):
            _spawn_task(run(hook))

    LOOP.call_soon_threadsafe(start)


def hello() -> dict[str, object]:
    """What a detached kernel tells each attach about itself."""
    pgid = os.getpgid(0)
    return {
        "pid": os.getpid(),
        "pgid": pgid if pgid == os.getpid() else None,
        "leader": albedo_proc.leader_token(os.getpid()),
        "hook_scope": True,
        "ready": READY.is_set(),
        "cells": len(CELL_TASKS),
        "background_cells": live_background_cells(),
        "quiescent": STATE.last_work[1] if STATE.last_work is not None else False,
        "bloated": STATE.last_work[2] if STATE.last_work is not None else False,
    }


def _deliver_queued(message: albedo_api.Incoming) -> None:
    if message["type"] == "snapshot":
        if bool(CELL_TASKS) or not QUEUE.empty():
            # A namespace mid-cell is no state to carry: the owner tries again later.
            send(state_reply(message, {"error": "a cell is still running"}))
        else:
            QUEUE.put_nowait(message)
    elif message["type"] == "restore":
        QUEUE.put_nowait(message)
    elif message["type"] == "execute":
        if message["id"] in FINISHED:
            resend_clips(FINISHED[message["id"]])
            send(FINISHED[message["id"]])
        elif message["id"] not in EXECUTING:
            EXECUTING.add(message["id"])
            QUEUE.put_nowait(message)


def _deliver_introspect(message_id: str) -> None:
    send(
        {
            "type": "introspected",
            "id": message_id,
            "names": sorted(
                name
                for name in NAMESPACE
                if name.isidentifier() and not name.startswith("_")
            ),
            "handles": [
                {"id": key, "repr": show(value)} for key, value in LIVE.items()
            ],
        }
    )


def _deliver_reply(message: albedo_api.Reply) -> None:
    future = PENDING.pop(message["id"], None)
    if future is not None and not future.done():
        future.set_result(message["value"])


def deliver(message: albedo_api.Incoming) -> None:
    if message["type"] not in UNCHANGING:
        STATE.changes += 1
    if message["type"] == "interrupt":
        interrupt_queued(message)
    elif message["type"] == "reply":
        _deliver_reply(message)
    elif message["type"] == "invoke":
        _spawn_task(serve_invoke(message))
    elif message["type"] == "introspect":
        _deliver_introspect(message["id"])
    elif message["type"] == "release":
        LIVE.pop(message["handle"], None)
    elif message["type"] == "job_stop":
        _spawn_task(serve_job_stop(message["id"]))
    elif message["type"] in ("job_list", "job_read"):
        _spawn_task(serve_job_view(dict(message)))
    elif message["type"] == "event":
        serve_event(dict(message))
    else:
        _deliver_queued(message)


def interrupt_queued(message: albedo_api.Interrupt) -> None:
    """An interrupt the reader thread found no running cell for. Here on the
    loop, the cell it names is still queued, or has started since and waits
    at an await, where cancelling reaches it."""
    reason = message.get("reason", "cancelled")
    task = OWNER_TASKS.get(message["id"])
    capture = CELL_CAPTURES.get(message["id"])
    if task is not None:
        _ = task.cancel()
    elif capture is not None:
        capture.interruption = reason
        _ = CELL_TASKS[message["id"]].cancel()
    elif message["id"] in EXECUTING:
        INTERRUPTS[message["id"]] = reason


class WorkError(albedo_api.HostError):
    pass


def unobserved_hook(method: str, args: dict[str, object]) -> bool:
    link = STATE.link
    if method not in ("hook.call", "hook.called") or not isinstance(
        link, albedo_link.SocketLink
    ):
        return False
    names = link.inner_hooks
    if names is None:
        return False
    call = args if method == "hook.call" else args.get("call")
    return (
        isinstance(call, dict)
        and isinstance(name := call.get("name"), str)
        and name not in names
    )


async def host(method: str, args: dict[str, object]) -> object:
    if unobserved_hook(method, args):
        return {}
    async with HOST_SLOTS:
        return await _host(method, args)


async def _host(method: str, args: dict[str, object]) -> object:
    key = secrets.token_hex(16)
    future: asyncio.Future[albedo_api.HostReply] = LOOP.create_future()
    PENDING[key] = future
    try:
        # Arguments the daemon could not read raise ValueError here.
        send({"type": "call", "id": key, "method": method, "args": args})
        answer = await future
    finally:
        _ = PENDING.pop(key, None)
    if answer["ok"]:
        return answer["value"]
    raise WorkError(answer["code"], answer["message"])


def host_now(method: str, args: dict[str, object]) -> object:
    """A host call for a synchronous API: blocks the calling thread, the
    loop's included, until the reply. Only for calls the host answers at
    once; an interrupt still ends the wait."""
    if unobserved_hook(method, args):
        return {}
    key = secrets.token_hex(16)
    arrived = threading.Event()
    answers: list[albedo_api.HostReply] = []
    WAITING[key] = (arrived, answers)
    try:
        send({"type": "call", "id": key, "method": method, "args": args})
        if not arrived.wait(HOST_NOW_TIMEOUT):
            raise WorkError(
                "timeout", f"{method} had no answer within {HOST_NOW_TIMEOUT:.0f}s"
            )
    finally:
        _ = WAITING.pop(key, None)
    answer = answers[0]
    if answer["ok"]:
        return answer["value"]
    raise WorkError(answer["code"], answer["message"])


def result_images(capture: Capture) -> list[object]:
    """A result's images, each clip's bytes sent beside it where the link
    carries raw parts."""
    link = STATE.link
    ship = link.send_blob if isinstance(link, albedo_link.SocketLink) else None
    return capture.encoded_images(ship)


def resend_clips(done: dict[str, object]) -> None:
    """Send again the parts of the clips a kept result names, which the
    owner may have lost since they first went out."""
    link = STATE.link
    if not isinstance(link, albedo_link.SocketLink):
        return
    images = done.get("images")
    if not isinstance(images, list):
        return
    for image in images:
        if isinstance(image, dict) and isinstance(digest := image.get("clip"), str):
            link.resend_blob(str(done["id"]), digest)


def attach_media(data: bytes, fps: float | None = None) -> str:
    """Attach a picture's or clip's bytes, a video sampled at `fps` frames a
    second when given, to the running cell; plugins reach this as
    api.attach_media."""
    return _image_capture().attach(bytes(data), fps)


def require_images() -> None:
    """Raise before costly work when the running cell cannot return images."""
    _image_capture().accept_images()


def _image_capture() -> Capture:
    capture = CELL.get()
    # Spawned tasks inherit context even after their creating cell finishes.
    if capture is None or capture.kind != "cell" or capture.id not in ACTIVE_CAPTURES:
        raise RuntimeError(
            "images attach to a running cell; "
            "background work has no result to carry them"
        )
    return capture


def active_media_cell() -> str:
    return _image_capture().id


def attach_host_media(
    cell_id: str, media: albedo_api.HostMedia, fps: float | None
) -> str:
    capture = _image_capture()
    if capture.id != cell_id:
        raise RuntimeError("this attachment belongs to a different cell")
    return capture.attach_host(media, fps)


def show_media(
    source: bytes | bytearray | memoryview | str | os.PathLike[str],
    *sources: bytes | bytearray | memoryview | str | os.PathLike[str],
    fps: float | None = None,
) -> albedo_api.Text:
    """Show images and audio or video clips, as bytes or paths, several at
    once, after the cell finishes.

    Images are PNG, JPEG or WebP, 5 MiB together. The daemon fits them to
    the model's edge limit on send. A clip is a whole WAV, MP3, AAC, FLAC,
    Ogg, MP4 or WebM file of a type the model reads, up to 20 MiB, and a
    cell's clips 40 MiB together. At
    most 4 attachments per cell; overflow is saved to paths named in the
    result. A single image over 5 MiB or clip over 20 MiB raises.

    fps asks the model to sample the videos of this call at that many frames
    a second, above 0 and within what the model takes; it raises for a model
    that takes none, or when any item is not a video.
    """
    capture = _image_capture()
    return _show(capture, (source, *sources), fps)


show_image = show_media


def _show(
    capture: Capture,
    items: tuple[bytes | bytearray | memoryview | str | os.PathLike[str], ...],
    fps: float | None,
) -> albedo_api.Text:
    sources: list[bytes | os.PathLike[str]] = []
    for item in items:
        if isinstance(item, (bytes, bytearray, memoryview)):
            sources.append(bytes(item))
        elif isinstance(item, (str, os.PathLike)):
            sources.append(pathlib.Path(item))
        else:
            raise TypeError(
                f"show_media takes bytes or a path, not {type(item).__name__}"
            )
    return albedo_api.Text("\n".join(capture.attach_all(sources, fps)))


def display(
    content: str,
    title: str = "",
    description: str = "",
) -> albedo_api.Text:
    """Display text, code, or a diff directly to the user in the transcript,
    with an optional title and description, instead of repeating it in your
    reply."""
    if not isinstance(content, str):
        raise TypeError(f"display content must be str, not {type(content).__name__}")
    if not isinstance(title, str):
        raise TypeError(f"display title must be str, not {type(title).__name__}")
    if not isinstance(description, str):
        raise TypeError(
            f"display description must be str, not {type(description).__name__}"
        )
    capture = CELL.get()
    if capture is None or capture.kind != "cell" or capture.id not in ACTIVE_CAPTURES:
        raise RuntimeError(
            "display attaches to a running cell; "
            "background work has no trace to carry it"
        )
    capture.trace.display(content, title=title, description=description)
    lines = len(content.splitlines()) if content else 0
    unit = "line" if lines == 1 else "lines"
    return albedo_api.Text(f"displayed content to user ({lines} {unit})")


async def parallel(*items: object, return_exceptions: bool = False) -> list[object]:
    """Await several awaitables at once and return their results in order.

    Pass job handles and calls together as they are created, or one iterable of
    them. Results come back in argument order. The
    first failure raises unless `return_exceptions=True`, which keeps the
    successes in their place."""
    calls: list[Awaitable[object]] = []
    for item in items:
        if inspect.isawaitable(item):
            calls.append(item)
            continue
        if isinstance(item, Iterable) and not isinstance(item, (str, bytes)):
            for part in item:
                if not inspect.isawaitable(part):
                    raise TypeError(
                        "parallel takes awaitables, not "
                        f"{type(part).__name__} in an iterable"
                    )
                calls.append(part)
            continue
        raise TypeError(
            "parallel takes awaitables or an iterable of them, not "
            f"{type(item).__name__}"
        )
    return list(
        await asyncio.gather(
            *(_awaited(call) for call in calls), return_exceptions=return_exceptions
        )
    )


async def _awaited(item: Awaitable[object]) -> object:
    """Await one item from inside its own coroutine. asyncio.gather keys its
    arguments in a dict, so it needs them hashable; a handle like a remote
    reference compares by value and is not."""
    return await item


async def end_turn(reason: str = "", *, force: bool = False) -> None:  # noqa: ARG001  # kept for compatibility; not sent anywhere
    """End this turn without user-facing output. Refuses if the current cell
    has stdout/stderr output or attached media, unless `force=True`.
    `reason` is not sent anywhere."""
    if not force and (capture := CELL.get()) is not None:
        _ = drain(final=True)
        if capture.seen or capture.images:
            raise RuntimeError(
                "end_turn cannot run when the cell has stdout/stderr output or "
                "attached media; use a separate silent cell or pass force=True"
            )
    try:
        await host("cells.end_turn", {})
    except WorkError as error:
        if error.code != "cell" or str(error) != "unknown cells operation":
            raise
        await host("cells.no_reply", {})


async def no_reply(reason: str = "", *, force: bool = False) -> None:
    """Backwards-compatible alias for `end_turn`."""
    await end_turn(reason, force=force)


NATIVE_LOCK = threading.RLock()
# Cells whose threads kept the kernel past its memory cap: a waiting caller's
# result asks the owner to replace the kernel (stop_threads).
HELD_PAST_CAP: set[str] = set()
# Sockets shut down and pool tasks cancelled to stop an interrupted cell's
# threads, until that cell's output says so (unblocked_note).
ENDED_WAITS = [0, 0]
DECODER = codecs.getincrementaldecoder("utf-8")("replace")
NATIVE_SINKS: dict[asyncio.Task[object], Capture] = {}
ACTIVE_CAPTURES: set[str] = set()


def retained(id: str) -> Capture:
    capture = ARCHIVES.get(id)
    if capture is None:
        raise LookupError(
            f"no retained output for {id!r}: only the 16 most recent cells and 64 "
            "most recent jobs keep output, so it may have rolled out; "
            "output.list() names what is kept, and a background job keeps its own "
            f"output on its handle: jobs[{id!r}].tail()"
        )
    return capture


READ_WATCHERS: dict[
    str, Callable[[], None] | weakref.WeakMethod[Callable[[], None]]
] = {}


def watch_output(id: str, notify: Callable[[], None]) -> None:
    """Notify reads while the output is retained, without owning a bound
    method's job."""

    def expired(reference: weakref.WeakMethod[Callable[[], None]]) -> None:
        if READ_WATCHERS.get(id) is reference:
            READ_WATCHERS.pop(id, None)

    try:
        READ_WATCHERS[id] = weakref.WeakMethod(notify, expired)
    except TypeError:
        # Functions and other callables need a strong reference to stay usable.
        READ_WATCHERS[id] = notify


class Output:
    async def read_shell(
        self, id: str, offset: int = 0, limit: int = 4000
    ) -> albedo_api.Record:
        """Read this session's retained human shell output, without running a command.

        Offsets count sanitized UTF-8 bytes. Follow next_offset until it is None;
        each page has text and next_offset and never splits a codepoint.
        """
        if not isinstance(id, str) or not id:
            raise ValueError("id must identify a user shell command in this session")
        if type(offset) is not int or offset < 0:
            raise ValueError("offset must be a nonnegative byte offset")
        if type(limit) is not int or not 4 <= limit <= PREVIEW:
            raise ValueError(f"limit must be between 4 and {PREVIEW} bytes")
        page = await host(
            "user_shell_output.read", {"id": id, "offset": offset, "limit": limit}
        )
        if not isinstance(page, dict):
            raise TypeError("expected page dict from user_shell_output.read")
        return albedo_api.Record(page)

    def read(
        self, id: str, offset: int = 0, limit: int = 4000
    ) -> albedo_api.OutputPage:
        """Read retained output by cell or job id, at most 64 KiB per call.
        Resume at page.next_offset. An unchanged offset means no more bytes
        can be read yet."""
        if limit > PREVIEW:
            raise ValueError(
                f"limit is at most {PREVIEW} per read; "
                "page through the rest with offset="
            )
        capture = retained(id)
        result = albedo_output.read_page(capture, offset, limit)
        notify = READ_WATCHERS.get(id)
        if isinstance(notify, weakref.WeakMethod):
            notify = notify()
        if notify is not None:
            try:  # noqa: SIM105
                notify()
            except Exception:  # noqa: BLE001, S110 -- plugin read-watcher failure must not fail the read
                pass  # a plugin's bookkeeping must not fail the read
        return result

    def list(self) -> albedo_api.ReadyList[dict[str, object]]:
        """Every retained channel: cells, background jobs, and 'native'.

        'native' holds bytes written to fd 1/2 while no cell was running; bytes a
        cell's subprocesses write land in that cell's own output instead.
        """
        return albedo_api.ReadyList(
            {"id": c.id, "kind": c.kind, "bytes": c.seen, "retained": c.retained}
            for c in ARCHIVES.values()
        )


class Stream(io.TextIOBase):
    @override
    def writable(self) -> bool:
        return True

    @override
    def write(self, text: str) -> int:
        with NATIVE_LOCK:  # bytes already in the pipe were written first and stay first
            _ = drain()
            (CELL.get() or STATE.native).write(text)
        return len(text)

    @override
    def flush(self) -> None:
        pass

    @override
    def fileno(self) -> int:
        return 1


def drain(*, final: bool = False) -> bool:
    """Fold whatever fd 1/2 already holds into the running cell; False once the
    pipe closes.

    Subprocesses and C extensions cannot be attributed through contextvars, so
    they are credited to the cell that is running, the way a terminal does.
    Both the pump thread and Python-level writes drain, so the two surfaces
    interleave in the order the bytes were produced. At a capture boundary,
    `final` hands over any unfinished UTF-8 sequence as a replacement character.
    """
    with NATIVE_LOCK:
        while True:
            try:
                data = os.read(STATE.native_fd, 65536)
                pipe_open = bool(data)
            except BlockingIOError:
                data, pipe_open = b"", True
            except OSError:
                data, pipe_open = b"", False
            text = DECODER.decode(data, final=not data and (final or not pipe_open))
            if text:
                sinks = list(NATIVE_SINKS.values())
                (sinks[0] if len(sinks) == 1 else STATE.native).write(text)
            if not data:
                return pipe_open


def native_output(fd: int) -> None:
    """Wake on output produced while no cell is writing."""
    try:
        while select.select([fd], [], [])[0] and drain():
            pass
    except OSError:
        return


def signal_if_active(capture: Capture) -> None:
    if capture is STATE.interrupt_capture and capture.id in ACTIVE_CAPTURES:
        os.kill(os.getpid(), signal.SIGINT)


def _finish_namespace_write(frame: FrameType) -> None:
    ns = frame.f_locals.get("self")
    key = frame.f_locals.get("key")
    if (
        isinstance(ns, Namespace)
        and isinstance(key, str)
        and key not in ns.protected
        and "value" in frame.f_locals
    ):
        dict.__setitem__(ns, key, frame.f_locals["value"])  # noqa: PLC2801  # bypasses Namespace.__setitem__


def _defer_namespace_interrupt(frame: FrameType | None, capture: Capture) -> bool:
    cur = frame
    while cur is not None:
        if cur.f_code is Namespace.__delitem__.__code__ and cur.f_back:
            # DELETE_NAME turns exceptions here into NameError. Deliver
            # SIGINT outside the delete. A Python trace hook can stall
            # on 3.11 while a blocked worker has a pending exception.
            albedo_alarms.deadlines.after(0.001, lambda: signal_if_active(capture))
            return True
        if cur.f_code is Namespace.__setitem__.__code__:
            _finish_namespace_write(cur)
            return False
        cur = cur.f_back
    return False


def interrupt(_signal: int, _frame: FrameType | None) -> None:
    with contextlib.suppress(RuntimeError):  # no running loop: not a bounded task
        if asyncio.current_task() in EXPIRED_TASKS:
            raise KeyboardInterrupt
    # A job's supervising task inherits the cell's context; the interrupt is
    # for the cell, which the queued cancellation reaches either way.
    if albedo_proc.SUPERVISING.get():
        return
    capture = CELL.get()
    # Only while its code runs: a SIGINT that lands after evaluate returns
    # would escape execute_cell's cleanup and end the kernel.
    if (
        capture is None
        or capture is not STATE.interrupt_capture
        or capture.id not in ACTIVE_CAPTURES
    ):
        return
    task = asyncio.current_task()
    # The queued cancellation already reached this cell. A delayed SIGINT
    # must not interrupt its cleanup, including the still-running job note.
    if task is None or task.cancelling():
        return
    if _defer_namespace_interrupt(_frame, capture):
        return
    raise KeyboardInterrupt


async def bounded[T](call: Callable[[], Awaitable[T]], timeout: float) -> T:
    """`await call()`, ended with TimeoutError after `timeout` seconds even
    while it holds the loop. The deadline fires on the alarm thread that ends
    cells: an awaiting call is cancelled, and synchronous code is interrupted
    with SIGINT the way a cell's is, raised only in this task."""
    me = asyncio.current_task()
    assert me is not None

    def expire() -> None:
        if not me.done():
            EXPIRED_TASKS.add(me)
            os.kill(os.getpid(), signal.SIGINT)

            def cancel_if_expired() -> None:
                if me in EXPIRED_TASKS and not me.done():
                    me.cancel()

            _ = LOOP.call_soon_threadsafe(cancel_if_expired)

    alarm = albedo_alarms.deadlines.after(timeout, expire)
    expired = False

    def finish_alarm() -> bool:
        alarm.cancel()
        was_expired = me in EXPIRED_TASKS
        EXPIRED_TASKS.discard(me)
        return was_expired

    try:
        try:
            return await call()
        finally:
            expired = finish_alarm()
    except KeyboardInterrupt, asyncio.CancelledError:
        # The outer handler also covers a SIGINT landing in the finally above.
        if expired or me in EXPIRED_TASKS:
            EXPIRED_TASKS.discard(me)
            if me.cancelling():
                _ = me.uncancel()
            raise TimeoutError(f"timed out after {timeout:g} s") from None
        raise


KERNEL_DIRS = {
    str(pathlib.Path(__file__).parent) + os.sep,
    str(pathlib.Path(os.path.realpath(__file__)).parent) + os.sep,
}
# Kernel frames a cell's code passes through without either raising there.
PASSAGES = {os.path.realpath(__file__), os.path.realpath(albedo_memory.__file__)}
CELL_FILE = re.compile(r"<albedo:[^>\"]*>")


def cell_traceback(error: BaseException) -> str:
    """`error`'s traceback for the cell's author: its own and library frames,
    plus the kernel frame that raised it, with the cell's file named `<cell>`."""
    report = traceback.TracebackException.from_exception(error)
    pending: list[traceback.TracebackException | None] = [report]
    seen: list[traceback.TracebackException] = []
    while pending:
        part = pending.pop()
        if part is None or any(part is done for done in seen):
            continue
        seen.append(part)
        frames = list(part.stack)
        kept = [
            frame
            for frame in frames
            if not any(frame.filename.startswith(root) for root in KERNEL_DIRS)
        ]
        if (
            frames
            and frames[-1] not in kept
            and os.path.realpath(frames[-1].filename) not in PASSAGES
        ):
            kept.append(frames[-1])
        part.stack = traceback.StackSummary.from_list(kept)
        pending += [part.__cause__, part.__context__, *(part.exceptions or [])]
    return CELL_FILE.sub("<cell>", "".join(report.format()))


_COUNTER_SUFFIX = re.compile(r"\b([A-Za-z_]+)[0-9A-F]\b")
_CORRUPTED_PREFIX = re.compile(
    r"^(?:n+|u32|u33|u4e|u00004e|(?:gpui)+)(?:[ ]{2,}\S|\}\s*$)"
)


def degenerate_reason(source: str) -> str | None:
    """Why an unstarted cell's source looks like token-stream corruption, or None."""
    if "\x00" in source:
        return "null bytes in cell source"
    lines = [
        _COUNTER_SUFFIX.sub(r"\1", line.strip())
        for line in source.splitlines()
        if len(line.strip()) > 20 and not line.strip().startswith("#")
    ]
    run = 1
    for prev, cur in zip(lines, lines[1:], strict=False):
        run = run + 1 if prev == cur else 1
        if run >= 4:
            return "repeated-line generation loop"
    for idx in range(len(lines) - 5):
        if (
            lines[idx] == lines[idx + 2] == lines[idx + 4]
            and lines[idx + 1] == lines[idx + 3] == lines[idx + 5]
        ):
            return "repeated-line generation loop"
    stray = sum(
        1 for line in source.splitlines() if _CORRUPTED_PREFIX.match(line) is not None
    )
    if stray >= 2:
        return "corrupted newline prefixes in multiline string"
    return None


def _raise_syntax(source: str, filename: str, node: ast.AST, message: str) -> None:
    lineno = getattr(node, "lineno", 1)
    col = getattr(node, "col_offset", 0) + 1
    end_lineno = getattr(node, "end_lineno", lineno)
    end_col_offset = getattr(node, "end_col_offset", None)
    end_col = col if end_col_offset is None else end_col_offset + 1
    lines = source.splitlines(keepends=True)
    line = lines[lineno - 1] if 1 <= lineno <= len(lines) else ""
    raise SyntaxError(message, (filename, lineno, col, line, end_lineno, end_col))


def _raise_tool(
    source: str, filename: str, node: ast.AST, name: str, *, deleting: bool = False
) -> None:
    message = _cannot_delete_tool(name) if deleting else _cannot_assign_tool(name)
    _raise_syntax(source, filename, node, message)


def _is_builtin_or_io_open(func: ast.expr) -> bool:
    if isinstance(func, ast.Name):
        return func.id == "open"
    return (
        isinstance(func, ast.Attribute)
        and func.attr == "open"
        and isinstance(func.value, ast.Name)
        and func.value.id == "io"
    )


def _open_call(call: ast.Call) -> tuple[ast.AST | None, ast.AST | None]:
    target: ast.AST | None = None
    mode: ast.AST | None = None
    if call.args and _is_builtin_or_io_open(call.func):
        target = call.args[0]
        mode = call.args[1] if len(call.args) >= 2 else None
    elif isinstance(call.func, ast.Attribute) and call.func.attr == "open":
        target = call.func.value
        mode = call.args[0] if call.args else None
    for kw in call.keywords:
        if kw.arg == "mode":
            mode = kw.value
    return target, mode


def _open_write_target(node: ast.AST) -> str | None:
    if not isinstance(node, ast.Call):
        return None
    target, mode = _open_call(node)
    if (
        target is not None
        and isinstance(mode, ast.Constant)
        and isinstance(mode.value, str)
        and "w" in mode.value
    ):
        return ast.dump(target)
    return None


def _is_read_mode(mode: ast.AST | None) -> bool:
    if mode is None:
        return True
    return (
        isinstance(mode, ast.Constant)
        and isinstance(mode.value, str)
        and "r" in mode.value
        and "w" not in mode.value
    )


def _open_read_target(node: ast.AST) -> str | None:
    if not isinstance(node, ast.Call):
        return None
    if isinstance(node.func, ast.Attribute) and node.func.attr in (
        "read_text",
        "read_bytes",
    ):
        return ast.dump(node.func.value)
    target, mode = _open_call(node)
    if target is not None and _is_read_mode(mode):
        return ast.dump(target)
    return None


TRUNCATION_GUIDANCE = (
    "open(path, 'w') truncates the file before evaluating .write(...) arguments; "
    "read the file into a variable before opening it for writing"
)


def _drop_tracked(name: str, *tables: dict[str, str]) -> None:
    for table in tables:
        table.pop(name, None)


def _write_calls(
    node: ast.AST, writers: dict[str, str]
) -> Iterator[tuple[ast.Call, str | None]]:
    for call in ast.walk(node):
        if not (
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Attribute)
            and call.func.attr in ("write", "writelines")
        ):
            continue
        holder = call.func.value
        if isinstance(holder, ast.Name):
            target = writers.get(holder.id)
        elif isinstance(holder, ast.NamedExpr):
            target = _open_write_target(holder.value)
        else:
            target = _open_write_target(holder)
        yield call, target


def _bind_with_item(
    item: ast.withitem, writers: dict[str, str], readers: dict[str, str]
) -> None:
    handle = item.optional_vars
    if handle is None:
        return
    if not isinstance(handle, ast.Name):
        for name in _bound_names(handle):
            _drop_tracked(name, writers, readers)
        return
    writer = _open_write_target(item.context_expr)
    if writer is not None:
        writers[handle.id] = writer
        return
    reader = _open_read_target(item.context_expr)
    if reader is not None:
        readers[handle.id] = reader
        return
    _drop_tracked(handle.id, writers, readers)


def _bind_assign(
    statement: ast.Assign, writers: dict[str, str], readers: dict[str, str]
) -> None:
    writer = _open_write_target(statement.value)
    reader = (
        _open_read_target(statement.value.value)
        if isinstance(statement.value, ast.NamedExpr)
        else _open_read_target(statement.value)
    )
    for target in statement.targets:
        if isinstance(target, ast.Name):
            if writer is not None:
                writers[target.id] = writer
            elif reader is not None:
                readers[target.id] = reader
            else:
                _drop_tracked(target.id, writers, readers)
        else:
            for name in _bound_names(target):
                _drop_tracked(name, writers, readers)


def _bind_statement(
    statement: ast.stmt, writers: dict[str, str], readers: dict[str, str]
) -> None:
    if isinstance(statement, ast.Assign):
        _bind_assign(statement, writers, readers)
        return
    if isinstance(statement, ast.AnnAssign) and isinstance(statement.target, ast.Name):
        writer = _open_write_target(statement.value) if statement.value else None
        if writer is not None:
            writers[statement.target.id] = writer
        else:
            _drop_tracked(statement.target.id, writers, readers)
        return
    for name in _bound_names(statement):
        _drop_tracked(name, writers, readers)


class _TruncateGuard:
    def __init__(self, source: str, filename: str) -> None:
        self._source = source
        self._filename = filename

    def _check_call(
        self, call: ast.Call, target: str | None, readers: dict[str, str]
    ) -> None:
        if target is None:
            return
        for arg in [*call.args, *(kw.value for kw in call.keywords)]:
            for sub in ast.walk(arg):
                if not isinstance(sub, ast.Call):
                    continue
                read = _open_read_target(sub)
                if (
                    read is None
                    and isinstance(sub.func, ast.Attribute)
                    and isinstance(sub.func.value, ast.Name)
                ):
                    # `reader.read()` through a tracked with- or reader-bound
                    # name reads the file that name was bound to.
                    read = readers.get(sub.func.value.id)
                if read == target:
                    _raise_syntax(
                        self._source, self._filename, call, TRUNCATION_GUIDANCE
                    )

    def _check_node(
        self, node: ast.AST, writers: dict[str, str], readers: dict[str, str]
    ) -> None:
        for call, target in _write_calls(node, writers):
            self._check_call(call, target, readers)

    def _scan_def(
        self,
        statement: ast.FunctionDef | ast.AsyncFunctionDef | ast.ClassDef,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        for dec in statement.decorator_list:
            self._check_node(dec, writers, readers)
        if isinstance(statement, ast.ClassDef):
            for base in statement.bases:
                self._check_node(base, writers, readers)
        _drop_tracked(statement.name, writers, readers)
        if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef)):
            shared = {
                name
                for node in ast.walk(statement)
                if isinstance(node, (ast.Global, ast.Nonlocal))
                for name in node.names
            }
            for name in shared:
                _drop_tracked(name, writers, readers)
        self.scan(list(statement.body), {}, {})

    def _scan_try(
        self,
        statement: ast.Try | ast.TryStar,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        self.scan(list(statement.body), writers, readers)
        for handler in statement.handlers:
            if handler.name:
                _drop_tracked(handler.name, writers, readers)
            self.scan(list(handler.body), writers, readers)
        self.scan(list(statement.orelse), writers, readers)
        self.scan(list(statement.finalbody), writers, readers)

    def _scan_with(
        self,
        statement: ast.With | ast.AsyncWith,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        for item in statement.items:
            self._check_node(item.context_expr, writers, readers)
            _bind_with_item(item, writers, readers)
        self.scan(list(statement.body), writers, readers)

    def _scan_for(
        self,
        statement: ast.For | ast.AsyncFor,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        self._check_node(statement.iter, writers, readers)
        for name in _bound_names(statement.target):
            _drop_tracked(name, writers, readers)
        self.scan(list(statement.body), writers, readers)
        self.scan(list(statement.orelse), writers, readers)

    def _scan_match(
        self,
        statement: ast.Match,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        self._check_node(statement.subject, writers, readers)
        for case in statement.cases:
            for name in _bound_names(case.pattern):
                _drop_tracked(name, writers, readers)
            self.scan(list(case.body), writers, readers)

    def _scan_statement(
        self,
        statement: ast.stmt,
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        if isinstance(statement, (ast.With, ast.AsyncWith)):
            self._scan_with(statement, writers, readers)
        elif isinstance(
            statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
        ):
            self._scan_def(statement, writers, readers)
        elif isinstance(statement, (ast.If, ast.While)):
            self._check_node(statement.test, writers, readers)
            self.scan(list(statement.body), writers, readers)
            self.scan(list(statement.orelse), writers, readers)
        elif isinstance(statement, (ast.For, ast.AsyncFor)):
            self._scan_for(statement, writers, readers)
        elif isinstance(statement, (ast.Try, ast.TryStar)):
            self._scan_try(statement, writers, readers)
        elif isinstance(statement, ast.Match):
            self._scan_match(statement, writers, readers)
        else:
            self._check_node(statement, writers, readers)
            _bind_statement(statement, writers, readers)

    def scan(
        self,
        statements: list[ast.stmt],
        writers: dict[str, str],
        readers: dict[str, str],
    ) -> None:
        for statement in statements:
            self._scan_statement(statement, writers, readers)


def _guard_truncate_before_read(source: str, tree: ast.Module, filename: str) -> None:
    """Refuse a write whose arguments read the file being truncated.

    The truncate lands before the write's arguments evaluate, whatever binds
    the writer: an inline call, a name a with statement or an assignment
    binds, or a with-bound reader the arguments read through. Statements are
    visited in order, and only provable shapes are refused: any other
    binding of a tracked name drops it, so a refusal never invents a
    relationship the source does not state.
    """
    _TruncateGuard(source, filename).scan(tree.body, {}, {})


class _ToolGuard:
    def __init__(self, source: str, filename: str, protected: set[str]) -> None:
        self._source = source
        self._filename = filename
        self._protected = protected

    def _walk_nested(self, node: ast.AST) -> None:
        for sub in ast.walk(node):
            if isinstance(sub, ast.Global):
                for name in sub.names:
                    if name in self._protected:
                        _raise_tool(self._source, self._filename, sub, name)

    def _walk_def(
        self, node: ast.FunctionDef | ast.AsyncFunctionDef | ast.ClassDef
    ) -> None:
        if node.name in self._protected:
            _raise_tool(self._source, self._filename, node, node.name)
        for dec in node.decorator_list:
            self.walk_module(dec)
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            for default in node.args.defaults + [
                item for item in node.args.kw_defaults if item is not None
            ]:
                self.walk_module(default)
        else:
            for base in node.bases:
                self.walk_module(base)
            for keyword in node.keywords:
                self.walk_module(keyword.value)
        self._walk_nested(node)

    def _check_import(self, node: ast.Import | ast.ImportFrom) -> None:
        if isinstance(node, ast.Import):
            for alias in node.names:
                bound = alias.asname or alias.name.split(".")[0]
                if bound in self._protected:
                    _raise_tool(self._source, self._filename, alias, bound)
            return
        for alias in node.names:
            bound = alias.asname or alias.name
            if bound in self._protected and not (
                node.module == "albedo" and bound == alias.name
            ):
                _raise_tool(self._source, self._filename, alias, bound)

    def _check_binding(self, node: ast.AST) -> None:
        if isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
            if node.id in self._protected:
                _raise_tool(
                    self._source,
                    self._filename,
                    node,
                    node.id,
                    deleting=isinstance(node.ctx, ast.Del),
                )
        elif isinstance(node, (ast.ExceptHandler, ast.MatchAs, ast.MatchStar)):
            if node.name in self._protected:
                _raise_tool(self._source, self._filename, node, node.name)
        elif isinstance(node, ast.MatchMapping):
            if node.rest in self._protected:
                _raise_tool(self._source, self._filename, node, node.rest)
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            self._check_import(node)

    def walk_module(self, node: ast.AST) -> None:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            self._walk_def(node)
            return
        if isinstance(node, ast.Lambda):
            for default in node.args.defaults + [
                item for item in node.args.kw_defaults if item is not None
            ]:
                self.walk_module(default)
            self._walk_nested(node.body)
            return
        if isinstance(
            node, (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)
        ):
            for sub in ast.walk(node):
                if isinstance(sub, ast.NamedExpr) and sub.target.id in self._protected:
                    _raise_tool(self._source, self._filename, sub.target, sub.target.id)
            return
        self._check_binding(node)
        for child in ast.iter_child_nodes(node):
            self.walk_module(child)


def _guard_tools(source: str, tree: ast.Module, filename: str) -> None:
    _guard_truncate_before_read(source, tree, filename)
    protected = NAMESPACE.protected
    if not protected:
        return
    guard = _ToolGuard(source, filename, protected)
    for statement in tree.body:
        guard.walk_module(statement)


# Cells whose source linecache holds, oldest first; see remember_source.
CELL_SOURCES: collections.OrderedDict[str, None] = collections.OrderedDict()
CELL_SOURCES_LIMIT = 256


def remember_source(source: str, filename: str) -> None:
    """Lets inspect.getsource read what a cell defined, as for a file: a filter
    or a callback saves its own source that way. linecache keeps an entry with
    no mtime through checkcache; the oldest cells' entries are dropped."""
    linecache.cache[filename] = (
        len(source),
        None,
        source.splitlines(keepends=True),
        filename,
    )
    CELL_SOURCES.pop(filename, None)
    CELL_SOURCES[filename] = None
    while len(CELL_SOURCES) > CELL_SOURCES_LIMIT:
        oldest, _ = CELL_SOURCES.popitem(last=False)
        _ = linecache.cache.pop(oldest, None)


def compile_cell(
    source: str, filename: str
) -> tuple[CodeType, CodeType | None, ast.Module]:
    """Compile every part before running; return the unmodified tree for state
    capture."""
    with warnings.catch_warnings():
        # A regex in a plain string ("\d") runs fine; its SyntaxWarning would
        # only ride along in the result.
        warnings.simplefilter("ignore", SyntaxWarning)
        tree = ast.parse(source, filename=filename)
        _guard_tools(source, tree, filename)
        original = ast.Module(body=list(tree.body), type_ignores=tree.type_ignores)
        last = tree.body[-1] if tree.body else None
        trailing = None
        if isinstance(last, ast.Expr):
            _ = tree.body.pop()
            trailing = ast.Expression(last.value)
        prefix: CodeType = compile(
            tree, filename, "exec", ast.PyCF_ALLOW_TOP_LEVEL_AWAIT
        )
        suffix: CodeType | None = (
            compile(trailing, filename, "eval", ast.PyCF_ALLOW_TOP_LEVEL_AWAIT)
            if trailing
            else None
        )
    return prefix, suffix, original


def _bound_names(node: ast.AST) -> set[str]:
    names = {
        item.id
        for item in ast.walk(node)
        if isinstance(item, ast.Name) and isinstance(item.ctx, (ast.Store, ast.Del))
    }
    for item in ast.walk(node):
        if isinstance(item, ast.ExceptHandler):
            if item.name:
                names.add(item.name)
        elif isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            names.add(item.name)
    return names


def _index_definition(key: str) -> None:
    if "#" in key:
        DEFINITION_ALIASES.setdefault(key.partition("#")[0], set()).add(key)


def _drop_definition(name: str) -> None:
    DEFINITIONS.pop(name, None)
    for key in DEFINITION_ALIASES.pop(name, ()):
        del DEFINITIONS[key]


def _decorator_source_span(
    statement: ast.stmt, lines: list[str], previous_end: int
) -> ast.stmt:
    if (
        not isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))
        or not statement.decorator_list
    ):
        return statement
    # A decorator expression may start after its @ on another line.
    # The preceding statement bounds the scan away from string contents.
    for index in range(previous_end, statement.lineno - 1):
        if lines[index].lstrip(" \t\f").startswith("@"):
            source_span = ast.copy_location(ast.Pass(), statement)
            source_span.lineno = index + 1
            source_span.col_offset = 0
            return source_span
    return statement


def _statement_bound_names(statement: ast.stmt) -> tuple[set[str], bool]:
    if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
        return {statement.name}, True
    if isinstance(statement, ast.Import):
        return {
            alias.asname or alias.name.split(".")[0] for alias in statement.names
        }, True
    if isinstance(statement, ast.ImportFrom):
        return {
            alias.asname or alias.name for alias in statement.names if alias.name != "*"
        }, True
    return _bound_names(statement), False


def _definition_changes(
    source: str, tree: ast.Module
) -> list[tuple[ast.stmt, set[str], str | None, bool]]:
    changes: list[tuple[ast.stmt, set[str], str | None, bool]] = []
    # Match Python source lines without splitting formfeeds or Unicode separators.
    lines = re.split(r"\r\n|\r|\n", source)
    previous_end = 0
    for statement in tree.body:
        source_span = _decorator_source_span(statement, lines, previous_end)
        previous_end = statement.end_lineno or statement.lineno
        names, definition = _statement_bound_names(statement)
        if names:
            changes.append(
                (
                    statement,
                    names,
                    ast.get_source_segment(source, source_span) if definition else None,
                    isinstance(statement, ast.Import),
                )
            )
    return changes


def _is_plain_dotted_import(statement: ast.stmt, name: str, *, is_import: bool) -> bool:
    return (
        is_import
        and isinstance(statement, ast.Import)
        and any(
            alias.name.startswith(name + ".") and alias.asname is None
            for alias in statement.names
        )
    )


def _has_dotted_import(statement: ast.stmt, *, is_import: bool) -> bool:
    return (
        is_import
        and isinstance(statement, ast.Import)
        and any("." in alias.name and alias.asname is None for alias in statement.names)
    )


def _record_captured_definition(
    statement: ast.stmt, names: set[str], segment: str, *, is_import: bool
) -> None:
    key = next(iter(names), "definition")
    if _has_dotted_import(statement, is_import=is_import):
        while key in DEFINITIONS:
            key += "#2"
    elif key in DEFINITIONS:
        _drop_definition(key)
    # One source segment is replayed once; its imports bind every listed name.
    if segment not in DEFINITIONS.values():
        DEFINITIONS[key] = segment
        _index_definition(key)


def capture_definitions(
    source: str, tree: ast.Module, upto_line: int | None = None
) -> None:
    for statement, names, segment, is_import in _definition_changes(source, tree):
        if (
            upto_line is not None
            and (statement.end_lineno or statement.lineno) >= upto_line
        ):
            continue
        for name in names:
            # Plain dotted imports share their root binding and must accumulate.
            if not _is_plain_dotted_import(statement, name, is_import=is_import):
                _drop_definition(name)
        if segment is not None:
            _record_captured_definition(statement, names, segment, is_import=is_import)


async def _run_compiled_cell(
    prefix: CodeType,
    suffix: CodeType | None,
    *,
    cell_id: str,
    durable: bool,
    on_started: Callable[[], None] | None,
) -> object:
    if durable:
        _ = await host("cells.started", {"id": cell_id})
    if on_started is not None:
        on_started()
    # Only a trailing expression has a value; a cell with an await runs
    # as a coroutine, which is not one.
    value: object = None
    NAMESPACE.prepare(prefix)
    if suffix is not None:
        NAMESPACE.prepare(suffix)
    ran: object = eval(prefix, NAMESPACE)  # noqa: S307  # executes compiled kernel cell bytecode
    if inspect.isawaitable(ran):
        _ = await ran
    if suffix is not None:
        value = eval(suffix, NAMESPACE)  # noqa: S307  # executes compiled kernel cell bytecode
        if inspect.isawaitable(value) and not isinstance(value, tuple(HANDLES)):
            value = await value
        NAMESPACE["_"] = value
    return value


async def evaluate(
    source: str,
    cell_id: str,
    *,
    durable: bool = False,
    on_started: Callable[[], None] | None = None,
) -> object:
    ACTIVE_CAPTURES.add(cell_id)
    prefix: CodeType | None = None
    tree: ast.Module | None = None
    try:
        prefix, suffix, tree = compile_cell(source, "<albedo:" + cell_id + ">")
        remember_source(source, "<albedo:" + cell_id + ">")
        value = await _run_compiled_cell(
            prefix,
            suffix,
            cell_id=cell_id,
            durable=durable,
            on_started=on_started,
        )
        capture_definitions(source, tree)
    except BaseException as error:
        filename = "<albedo:" + cell_id + ">"
        line = next(
            (
                lineno
                for frame, lineno in traceback.walk_tb(error.__traceback__)
                if frame.f_code.co_filename == filename
            ),
            None,
        )
        if tree is not None and line is not None:
            capture_definitions(source, tree, line)
        if prefix is None:
            setattr(error, "_albedo_unstarted", True)  # noqa: B010
        if not hasattr(error, "_albedo_cell_id"):
            setattr(error, "_albedo_cell_id", cell_id)  # noqa: B010
        raise
    else:
        return value
    finally:
        NAMESPACE.reconcile()
        ACTIVE_CAPTURES.discard(cell_id)


def _saved_cell_fields(raw: object, method: str) -> tuple[str, str]:
    if not isinstance(raw, dict):
        raise TypeError(f"expected cell dict from {method}")
    cell_id, source = raw.get("id"), raw.get("source")
    if not isinstance(cell_id, str) or not isinstance(source, str):
        raise TypeError(f"expected id and source strings from {method}")
    return cell_id, source


def _forward_saved_cell_output(outer: Capture, capture: Capture, cell_id: str) -> None:
    outer.write("[cell " + cell_id + "]\n" + capture.read(0, CELL_PREVIEW))
    for item in capture.images:
        # a saved cell's receipt can't attach to its caller.
        if isinstance(item.payload, str):
            continue
        try:
            note = outer.attach(item.payload, item.fps)
            if note.startswith("not attached"):
                outer.write(f"[image from cell {cell_id} {note}]\n")
        except ValueError as dropped:
            outer.write(f"[image from cell {cell_id} dropped: {dropped}]\n")


def _parse_replacements(
    replacements: Iterable[Sequence[object]],
) -> list[tuple[str, str]]:
    pairs: list[tuple[str, str]] = []
    for raw_pair in replacements:
        pair = tuple(raw_pair)
        if len(pair) != 2 or not (
            isinstance(pair[0], str) and isinstance(pair[1], str)
        ):
            raise ValueError("replacements must be (old, new) string pairs")
        pairs.append((pair[0], pair[1]))
    return pairs


async def _check_cell_draft(id: str, pairs: list[tuple[str, str]]) -> str | None:
    source = await host("cells.draft", {"id": id, "replacements": pairs})
    if not isinstance(source, str):
        raise TypeError("expected source string from cells.draft")
    try:
        _ = compile_cell(source, "<albedo:" + id + ":check>")
    except (SyntaxError, ValueError) as error:
        return "".join(traceback.format_exception_only(type(error), error)).strip()
    return None


def _nested_cell_capture(cell_id: str, outer: Capture | None) -> Capture:
    capture = Capture(
        cell_id,
        text_only=outer is not None and outer.text_only,
        media=() if outer is None else outer.media,
        max_fps=None if outer is None else outer.max_fps,
        clip_room=None if outer is None else outer.room_left(),
        max_clip_bytes=MAX_CLIP_BYTES if outer is None else outer.max_clip_bytes,
    )
    remember(capture)
    capture.trace.snapshots = outer is not None and outer.trace.snapshots
    return capture


class Cells:
    """Immutable saved source. Repairs never automatically repeat side effects."""

    last_id: str | None = None

    async def read(
        self,
        id: str,
        *,
        start_line: object = 1,
        end_line: object = None,
        limit: object = 8000,
    ) -> str:
        """Return source lines, capped at `limit` bytes. Narrow with
        start_line/end_line."""
        if (
            not isinstance(start_line, int)
            or start_line < 1
            or (
                end_line is not None
                and (not isinstance(end_line, int) or end_line < start_line)
            )
        ):
            raise ValueError("expected positive inclusive line numbers")
        if not isinstance(limit, int) or limit < 1:
            raise ValueError("limit must be a positive byte count")
        cell_read(id)
        _, source = _saved_cell_fields(
            await host("cells.read", {"id": id}), "cells.read"
        )
        lines = source.splitlines(keepends=True)
        data = "".join(lines[start_line - 1 : end_line]).encode(
            "utf-8", errors="replace"
        )
        if len(data) <= limit:
            return data.decode("utf-8", errors="ignore")
        return data[:limit].decode("utf-8", errors="ignore") + (
            f"\n[{limit} of {len(data)} bytes; the cell has {len(lines)} lines; "
            f"narrow with start_line/end_line or raise limit]"
        )

    async def info(self, id: str) -> albedo_api.Record:
        """Status (ok, error, interrupted, started, saved, lost, unavailable),
        parentage, whether the cell started, and how long a finished cell
        ran, without its source."""
        cell_read(id)
        cell = await host("cells.read", {"id": id})
        if not isinstance(cell, dict):
            raise TypeError("expected cell dict from cells.read")
        return albedo_api.Record(
            (str(key), value) for key, value in cell.items() if key != "source"
        )

    async def cancel(self, id: str) -> bool:
        """Request cancellation of a running cell and suppress its completion wake."""
        return cancel_cell(id, quiet=False)

    async def list(self, limit: int = 20) -> albedo_api.ReadyList[albedo_api.Record]:
        """Session cells, newest first: id, status, parent, and first line.
        Unlike output.list(), it reaches cells whose output has rolled out."""
        cells = await host("cells.list", {"limit": limit})
        return albedo_api.ReadyList(
            albedo_api.Record(cell) for cell in _dict_items(cells)
        )

    async def trace(self, id: str) -> dict[str, object]:
        """Recorded cell activity and file diffs, not a complete list of effects.

        Diffs can be large; inspect the fields rather than printing the whole trace.
        """
        cell_read(id)
        trace = await host("cells.trace", {"id": id})
        if not isinstance(trace, dict):
            raise TypeError("expected trace dict from cells.trace")
        return trace

    async def run(
        self,
        id: str,
        replacements: Iterable[Sequence[object]] = (),
        *,
        allow_partial: bool = False,
        check: bool = False,
    ) -> object:
        """Repair exact unique text and execute a new saved copy.

        check=True compiles the rewrite and returns its compile error, or None when
        it compiles; nothing is saved and nothing runs.
        Use the compile-only check first for a cell that started. Traces can omit
        effects; inspect relevant external state too. Use allow_partial=True only
        if rerunning the whole cell is safe and authorized. A cell that failed to
        compile does not need the replay override.
        """
        pairs = _parse_replacements(replacements)
        if check:
            return await _check_cell_draft(id, pairs)
        cell_id, cell_source = _saved_cell_fields(
            await host(
                "cells.prepare",
                {"id": id, "replacements": pairs, "allow_partial": allow_partial},
            ),
            "cells.prepare",
        )
        self.last_id = cell_id
        outer = CELL.get()
        capture = _nested_cell_capture(cell_id, outer)
        token = CELL.set(capture)
        outer_sink = swap_sink(capture)
        began = LOOP.time()
        value: object = None
        error: BaseException | None = None
        status = "ok"
        try:
            value = await evaluate(cell_source, cell_id, durable=True)
            text = "" if value is None else show(value)
        except BaseException as failure:  # noqa: BLE001 -- capture any cell evaluation failure as durable cell status
            error = failure
            status = (
                "interrupted"
                if isinstance(
                    failure,
                    (
                        KeyboardInterrupt,
                        asyncio.CancelledError,
                        albedo_memory.CellMemoryCap,
                    ),
                )
                else "error"
            )
            capture.write(cell_traceback(failure))
            text = ""
        finally:
            _ = swap_sink(outer_sink)
            CELL.reset(token)
            if outer is not None:
                _forward_saved_cell_output(outer, capture, cell_id)
        deliver_trace(capture)
        _ = await host(
            "cells.finish",
            {
                "id": cell_id,
                "outcome": {
                    "id": cell_id,
                    "status": status,
                    "duration": round(LOOP.time() - began, 3),
                    "output": capture.preview(status),
                    "value": text,
                    "truncated": capture.seen > CELL_PREVIEW,
                    "images": result_images(capture),
                },
            },
        )
        capture.clear_images()
        if error is not None:
            raise error
        return value


INJECTED: set[str] = {"__name__", "__builtins__", "_"}


def swap_sink(capture: Capture | None) -> Capture | None:
    task = asyncio.current_task()
    assert task is not None
    with NATIVE_LOCK:
        _ = drain(final=True)
        previous = NATIVE_SINKS.pop(task, None)
        if capture is not None:
            NATIVE_SINKS[task] = capture
        return previous


def current_cell() -> str | None:
    capture = CELL.get()
    return capture.id if capture is not None else None


def background_capture(id: str) -> Capture:
    """A retained channel for a plugin's background work, addressable through
    `output`."""
    capture = Capture(id, "job")
    remember(capture)
    return capture


def remember(capture: Capture) -> None:
    """Keep the newest captures of each kind, so a flood of jobs never evicts
    cell output."""
    ARCHIVES[capture.id] = capture
    ARCHIVES.move_to_end(capture.id)
    counts = collections.Counter(held.kind for held in ARCHIVES.values())
    for key, held in list(ARCHIVES.items()):
        if counts[held.kind] > LIMITS[held.kind] and key not in EXECUTING:
            forget_output(key)
            counts[held.kind] -= 1


def save_kernel(path: str) -> dict[str, object]:
    """Retained cell and job output, described by spill files, and the plugins'
    own state, so a kernel restored from `path` reads them as this one did.
    What could not be kept is named in "lost" for the restore to report."""
    archives: list[dict[str, object]] = []
    lost: list[str] = []
    for capture in ARCHIVES.values():
        if capture.kind in ("cell", "job", "native"):
            saved = capture.persist()
            if saved is None:
                lost.append(capture.id)
            else:
                archives.append(saved)
    plugins: dict[str, object] = {}
    for name, (save, _) in STATE_HOOKS.items():
        try:
            plugins[name] = save(path)
        except albedo_api.PartialSave as partial:
            plugins[name] = partial.state
            lost.extend(f"{name}: {part}" for part in partial.lost)
        except Exception as error:  # noqa: BLE001 -- isolate plugin state save failure and record it as lost
            # Lost like before it could be saved; the reason reaches the daemon.
            lost.append(f"{name}: {type(error).__name__}: {error}"[:200])
    return {
        "archives": archives,
        "backgrounded": save_backgrounded_jobs(path),
        "plugins": plugins,
        "lost": lost,
    }


def _restore_archives(raw_archives: object, lost: list[str]) -> dict[str, Capture]:
    captures: dict[str, Capture] = {}
    for entry in _dict_items(raw_archives):
        try:
            capture = Capture.revive(entry)
            if capture.spill is not None and not pathlib.Path(capture.spill).exists():
                raise FileNotFoundError(capture.spill)
        except OSError:
            lost.append(str(entry["id"]))
            continue
        captures[capture.id] = capture
        if capture.kind == "native":
            with NATIVE_LOCK:
                STATE.native = capture
                remember(capture)
        elif capture.id not in ARCHIVES:
            remember(capture)
    return captures


def _restore_plugins(
    raw_plugins: object, captures: dict[str, Capture], lost: list[str]
) -> None:
    plugins = raw_plugins if isinstance(raw_plugins, dict) else {}
    for name, (_, restore) in STATE_HOOKS.items():
        if name in plugins:
            try:
                restore(plugins[name], captures)
            except Exception as error:  # noqa: BLE001 -- isolate plugin state restore failure and record it as lost
                lost.append(f"{name}: {type(error).__name__}: {error}"[:200])


def restore_kernel(saved: object) -> list[str]:
    """Revive retained output and the plugins' state; returns what was lost:
    output the save could not keep or whose file is gone, and plugin state
    that would not save or restore."""
    if not isinstance(saved, dict):
        return []
    raw_lost = saved.get("lost")
    lost = (
        [item for item in raw_lost if isinstance(item, str)]
        if isinstance(raw_lost, list)
        else []
    )
    captures = _restore_archives(saved.get("archives"), lost)
    with BACKGROUNDED_LOCK:
        for e in _dict_items(saved.get("backgrounded")):
            if (cid := str(e["id"])) in captures and cid not in BACKGROUNDED:
                BACKGROUNDED[cid] = {**e, "state": "exited", "capture": captures[cid]}
    _restore_plugins(saved.get("plugins"), captures, lost)
    return lost


def snapshot(path: str) -> dict[str, object]:
    """Save the namespace to `path`, unless nothing changed since the last save
    there: an idle kernel kept for names it cannot save writes nothing."""
    if (
        STATE.saved is not None
        and STATE.saved.path == path
        and STATE.saved.changes == STATE.changes
        and file_id(path) == STATE.saved.identity
    ):
        return STATE.saved.report
    changes = STATE.changes
    kernel = save_kernel(path)
    state = albedo_state.save_state(
        path, NAMESPACE, DEFINITIONS, INJECTED, kernel, log=record_death
    )
    state["output_lost"] = kernel["lost"]
    written = file_id(path)
    STATE.saved = (
        None
        if "error" in state or written is None
        else SavedSnapshot(path, changes, written, state)
    )
    return state


def file_id(path: str) -> tuple[int, int] | None:
    try:
        stat = pathlib.Path(path).stat()
    except OSError:
        return None
    return stat.st_mtime_ns, stat.st_size


def state_reply(
    message: albedo_api.State, state: dict[str, object] | None = None
) -> dict[str, object]:
    if state is None:
        path = message["path"]
        state = (
            snapshot(path)
            if message["type"] == "snapshot"
            else albedo_state.load_state(
                path,
                NAMESPACE,
                DEFINITIONS,
                restore_kernel,
                archive=message.get("originals"),
                log=record_death,
            )
        )
        if message["type"] != "snapshot":
            DEFINITION_ALIASES.clear()
            for key in DEFINITIONS:
                _index_definition(key)
        if "lazy" in state and "error" not in state:
            identity = file_id(path)
            if identity is not None:
                report = dict(state)
                report["saved"] = report.pop("restored", [])
                STATE.saved = SavedSnapshot(path, STATE.changes, identity, report)
    return {
        "type": "done",
        "id": message["id"],
        "status": "error" if "error" in state else "ok",
        "output": "",
        "value": "",
        "truncated": False,
        "state": state,
    }


# One invoke reply's value, encoded. The frame guard is 8 MiB; the rest holds
# the envelope and a job's mirrored state (its escaped tail). A job's whole
# read is at most 1 MiB, which JSON escapes to at most 6 MiB (\u0000 for each
# control byte), so it crosses whole, as it reads locally.
MAX_RESULT_BYTES = albedo_link.MAX_FRAME - 1024 * 1024


def retain(value: object) -> str:
    """Keep one live object addressable by the owner; identity-stable, oldest
    rolls out."""
    for key, held in LIVE.items():
        if held is value:
            LIVE.move_to_end(key)
            return key
    key = secrets.token_hex(16)
    LIVE[key] = value
    LIVE.move_to_end(key)
    while len(LIVE) > LIVE_LIMIT:
        LIVE.popitem(last=False)
    capture = getattr(value, "capture", None)
    if isinstance(capture, Capture):
        _spawn_task(_mirror(key, value, capture))
    return key


def _raise_failed(value: object) -> NoReturn:
    if isinstance(value, BaseException):
        raise value
    raise RuntimeError(str(value))


def _mirror_state(obj: object, capture: Capture) -> dict[str, object]:
    """One snapshot of a captured object: what the owner's tail() and poll()
    answer from."""
    tail = capture.tail(MIRROR_TAIL)
    return {
        "job": getattr(obj, "id", None),
        "seen": capture.seen,
        "tail": tail.decode("utf-8", errors="ignore"),
        "tail_bytes": len(tail),
        "exit_code": getattr(obj, "exit_code", None),
        "timed_out": getattr(obj, "timed_out", False),
        "duration": getattr(obj, "duration", None),
    }


async def _mirror(key: str, obj: object, capture: Capture) -> None:
    """Stream one live reference's output tail, so the owner reads it without a
    round trip.

    Frames are coalesced to the mirror interval; the final frame carries the
    completion state, and the pump ends once the object has settled and quieted.
    """
    seen, quiet = -1, 0
    while LIVE.get(key) is obj:
        await asyncio.sleep(MIRROR_INTERVAL)
        changed = capture.seen != seen
        if changed:
            seen, quiet = capture.seen, 0
        else:
            quiet += 1
        finished = getattr(obj, "exit_code", None)
        if changed or (finished is not None and quiet <= 1):
            send({"type": "mirror", "handle": key, **_mirror_state(obj, capture)})
        if finished is not None and quiet >= 3:
            return


def _invoke_reply(
    call_id: str, result: object, state: dict[str, object] | None = None
) -> dict[str, object]:
    """One reference per result: inline the value when it can cross, retain it live.

    Typed composites (dataclasses, list subclasses) get both, so the owner can
    read them as values and still call methods on the live remote object. Plain
    data crosses raw: its methods are pure and its state already crossed, so a
    remote call would be the same computation plus a network fee, and retaining
    it would evict live references worth keeping.
    """
    try:
        wire = encode(result)
        # As the link writes it, so a value that passes here is one it sends.
        encoded = albedo_link.encode(wire)
    except Unencodable, TypeError, ValueError, RecursionError:
        reply: dict[str, object] = {
            "type": "invoked",
            "id": call_id,
            "ok": True,
            "handle": retain(result),
        }
        if state is not None:
            reply["state"] = state
        return reply
    if len(encoded) > MAX_RESULT_BYTES:
        return {
            "type": "invoked",
            "id": call_id,
            "ok": False,
            "error": {
                "ename": "RemoteValueError",
                "evalue": f"result is {len(encoded)} bytes, over the "
                f"{MAX_RESULT_BYTES}-byte ceiling",
                "traceback": [],
            },
        }
    typed = (isinstance(result, list) and type(result) is not list) or (
        dataclasses.is_dataclass(result) and not isinstance(result, type)
    )
    if typed:
        return {
            "type": "invoked",
            "id": call_id,
            "ok": True,
            "handle": retain(result),
            "value": wire,
        }
    if state is not None:
        return {
            "type": "invoked",
            "id": call_id,
            "ok": True,
            "handle": retain(result),
            "state": state,
        }
    return {"type": "invoked", "id": call_id, "ok": True, "value": wire}


def _resolve_owner_ref(ref: str) -> object:
    obj = LIVE.get(ref)
    if obj is None:
        raise LookupError(f"live reference {ref!r} is gone")
    return obj


async def _resolve_owner_pending(pending: str) -> object:
    future = PENDING_OBJECTS.get(pending)
    if future is None:
        raise LookupError(f"pending call {pending!r} is gone")
    ok, resolved = await future
    if not ok:
        _raise_failed(resolved)
    return resolved


async def _resolve_owner_encoded_dict(pairs: list[object]) -> dict[object, object]:
    # A dict whose keys JSON cannot hold, or shaped like a marker.
    entries: list[tuple[object, object]] = []
    for pair in pairs:
        if not isinstance(pair, list) or len(pair) != 2:
            raise ValueError("invalid owner dict argument")
        entries.append((pair[0], pair[1]))
    return {await _owner_args(key): await _owner_args(item) for key, item in entries}


async def _owner_dict_arg(value: dict[object, object]) -> object:
    if set(value) == {"__ref__"} and isinstance(ref := value.get("__ref__"), str):
        return _resolve_owner_ref(ref)
    if set(value) == {"pending"} and isinstance(pending := value.get("pending"), str):
        return await _resolve_owner_pending(pending)
    if set(value) == {"__bytes__"} and isinstance(value.get("__bytes__"), str):
        return decode(value)
    if set(value) == {"__dict__"} and isinstance(pairs := value["__dict__"], list):
        return await _resolve_owner_encoded_dict(pairs)
    return {key: await _owner_args(item) for key, item in value.items()}


async def _owner_args(value: object) -> object:
    """Resolve owner argument markers back to what the call expects.

    `{"__ref__": id}` names a live reference and `{"pending": id}` a call whose
    result this argument uses, resolved in order like a pending target, so an
    argument raced ahead of its own reply still lands. `{"__bytes__": b64}` is
    byte data, the same marker a reply value uses, decoded by albedo_values.
    """
    if isinstance(value, dict):
        return await _owner_dict_arg(value)
    if isinstance(value, list):
        return [await _owner_args(item) for item in value]
    return value


def _resolve(name: str) -> object:
    """The callable a namespace-path invoke addresses; handles resolve before this."""
    parts = name.split(".") if name else []
    if not all(part.isidentifier() and not part.startswith("_") for part in parts):
        raise ValueError(f"unaddressable owner invoke: {name!r}")
    obj = NAMESPACE.get(parts[0]) if parts else None
    if obj is None:
        raise LookupError(
            "no remote binding "
            + repr(parts[0] if parts else name)
            + "; rem.tools() lists what exists"
        )
    for part in parts[1:]:
        obj = getattr(obj, part)
    return obj


async def _target_object(target: object) -> object | None:
    """The object a target names: a live reference, a pending call's result, or nothing.

    A `{"pending": id}` target waits for the call that produced the object, so
    method calls raced ahead of their own reply still resolve in order.
    """
    if not isinstance(target, dict):
        return None
    key = target.get("handle")
    if isinstance(key, str):
        obj = LIVE.get(key)
        if obj is None:
            raise LookupError(f"live reference {key!r} is gone")
        return obj
    pending = target.get("pending")
    if isinstance(pending, str):
        future = PENDING_OBJECTS.get(pending)
        if future is None:
            raise LookupError(f"pending call {pending!r} is gone")
        ok, value = await future
        if not ok:
            _raise_failed(value)
        return value
    return None


def _method(base: object, name: str) -> object:
    """The attribute path `name` names on a live or pending object."""
    parts = name.split(".") if name else []
    if not all(part.isidentifier() and not part.startswith("_") for part in parts):
        raise ValueError(f"unaddressable owner invoke: {name!r}")
    call = base
    for part in parts:
        call = getattr(call, part)
    return call


def _mirror_base(base: object) -> None:
    """A call such as text() can see its job end, and the owner reads
    exit_code from the mirror, so the job's state goes ahead of the reply."""
    capture = getattr(base, "capture", None)
    if isinstance(capture, Capture):
        key = next((key for key, held in LIVE.items() if held is base), None)
        if key is not None:
            send({"type": "mirror", "handle": key, **_mirror_state(base, capture)})


def _failed_reply(call_id: str, error: BaseException) -> dict[str, object]:
    if isinstance(error, asyncio.CancelledError):
        # The owner cancelled its wait; the remote effect may continue, and the
        # live reference (a running job, for instance) stays addressable.
        return {
            "type": "invoked",
            "id": call_id,
            "ok": False,
            "cancelled": True,
            "error": {
                "ename": "CancelledError",
                "evalue": "the owner cancelled this wait; the remote effect "
                "may continue and its reference stays addressable",
                "traceback": [],
            },
        }
    return {
        "type": "invoked",
        "id": call_id,
        "ok": False,
        "error": {
            "ename": type(error).__name__,
            "evalue": str(error)[:8192],
            "traceback": "".join(traceback.format_exception(error)).splitlines()[-8:],
        },
    }


def _make_chain(
    root_id: str,
    root: tuple[bool, object],
    chain: list[tuple[str, str, str, list[object], dict[str, object]]],
) -> list[tuple[str, bool, object, object]]:
    """Make each chained call on the result it names, in order and without
    yielding, so nothing the loop runs comes between them: a job's pipe is
    attached before the job's first output is read."""
    made = {root_id: root}
    outcomes: list[tuple[str, bool, object, object]] = []
    for call_id, target, name, args, kwargs in chain:
        ok, base = made[target]
        value = base
        if ok:
            try:
                call = _method(base, name)
                if not callable(call):
                    raise TypeError(f"owner invoke {name!r} is not callable")
                value = call(*args, **kwargs)
            except Exception as error:  # noqa: BLE001 -- capture chained owner-invoke error for its reply
                ok, value = False, error
        made[call_id] = (ok, value)
        outcomes.append((call_id, ok, value, base))
    return outcomes


async def _resolve_chained(
    call_id: str, *, ok: bool, value: object, base: object
) -> tuple[object, dict[str, object]]:
    if not ok:
        _raise_failed(value)
    result = value
    if inspect.isawaitable(result) and not isinstance(result, tuple(HANDLES)):
        result = await result
    _mirror_base(base)
    capture = getattr(result, "capture", None)
    state = _mirror_state(result, capture) if isinstance(capture, Capture) else None
    return result, _invoke_reply(call_id, result, state)


async def _finish_chained(
    call_id: str, *, ok: bool, value: object, base: object
) -> None:
    """Settle and answer one chained call, the way serve_invoke answers its own."""
    future = PENDING_OBJECTS.get(call_id)
    failure: BaseException | None = None
    result: object = None
    try:
        result, reply = await _resolve_chained(call_id, ok=ok, value=value, base=base)
    except BaseException as error:  # noqa: BLE001 -- settle pending future and return error reply for chained call
        failure = error
        reply = _failed_reply(call_id, error)
    finally:
        if future is not None and not future.done():
            future.set_result(
                (failure is None, failure if failure is not None else result)
            )
    send(reply)


async def _resolve_chain_entries(
    message: albedo_api.Invoke,
) -> list[tuple[str, str, str, list[object], dict[str, object]]]:
    chain: list[tuple[str, str, str, list[object], dict[str, object]]] = []
    for entry in message.get("then", []):
        chain.append(
            (
                entry["id"],
                entry["target"]["pending"],
                entry["name"],
                [await _owner_args(item) for item in entry.get("args", ())],
                {
                    key: await _owner_args(item)
                    for key, item in entry.get("kwargs", {}).items()
                },
            )
        )
    return chain


async def _execute_owner_invoke(
    call_id: str,
    message: albedo_api.Invoke,
) -> tuple[
    object,
    dict[str, object] | None,
    list[tuple[str, bool, object, object]] | None,
]:
    async with OWNER_CALLS:
        base = await _target_object(message.get("target"))
        chained: list[tuple[str, bool, object, object]] | None = None
        if message.get("await") is True:
            if base is None:
                raise ValueError("await needs a live or pending reference target")
            # A settled object that cannot be awaited (a spawned Browser) is
            # the result itself; the reply retains it as the same live
            # reference, so nothing is orphaned.
            result: object = await base if inspect.isawaitable(base) else base
        else:
            name = message.get("name", "")
            call = _resolve(name) if base is None else _method(base, name)
            args = [await _owner_args(item) for item in message.get("args", [])]
            kwargs = {
                key: await _owner_args(item)
                for key, item in message.get("kwargs", {}).items()
            }
            # Chained arguments resolve first: once the call is made, its
            # chain must follow with nothing awaited in between.
            chain = await _resolve_chain_entries(message)
            if not callable(call):
                raise TypeError(f"owner invoke {name!r} is not callable")
            result = call(*args, **kwargs)
            if inspect.isawaitable(result) and not isinstance(result, tuple(HANDLES)):
                result = await result
            _mirror_base(base)
            chained = _make_chain(call_id, (True, result), chain)
        capture = getattr(result, "capture", None)
        state = _mirror_state(result, capture) if isinstance(capture, Capture) else None
        return result, state, chained


async def serve_invoke(message: albedo_api.Invoke) -> None:
    """One owner tool call: resolve, call, await by the cell rule, answer one reference.

    The reply inlines the value when it can cross and otherwise retains the
    object as a live reference; `value` and `handle` are one concept. Awaitables
    run to completion unless their class is a registered handle, the same rule
    the local evaluator applies, so a tool's remote shape matches its local one.
    An explicit await of a live reference awaits it only when the object is
    awaitable (a job); otherwise the object is the answer, as a reference, so
    awaiting a call whose result is a plain live object (a spawned Browser)
    settles into that reference instead of raising.
    A job's reply carries its state, final when awaited, so the owner's poll() is
    never racy and the owner can match the job's wake to its reference before
    any mirror frame arrives. Every call's result object is retained briefly as
    a pending target for method calls that raced ahead of the reply.
    """
    call_id = message["id"]
    task = asyncio.current_task()
    assert task is not None
    OWNER_TASKS[call_id] = task
    future: asyncio.Future[tuple[bool, object]] = LOOP.create_future()
    PENDING_OBJECTS[call_id] = future
    PENDING_OBJECTS.move_to_end(call_id)
    entries = message.get("then", [])
    for entry in entries:
        PENDING_OBJECTS[entry["id"]] = LOOP.create_future()
    while len(PENDING_OBJECTS) > LIVE_LIMIT:
        PENDING_OBJECTS.popitem(last=False)
    chained: list[tuple[str, bool, object, object]] | None = None
    reply: dict[str, object]
    result: object = None
    state: dict[str, object] | None = None
    failure: BaseException | None = None
    try:
        result, state, chained = await _execute_owner_invoke(call_id, message)
    except BaseException as error:  # noqa: BLE001 -- translate any owner-invoke failure into an error reply
        failure = error
        reply = _failed_reply(call_id, error)
    else:
        reply = _invoke_reply(call_id, result, state)
    finally:
        OWNER_TASKS.pop(call_id, None)
        if not future.done():
            future.set_result(
                (failure is None, failure if failure is not None else result)
            )
    send(reply)
    if chained is None:
        # The call failed before its chain was made: each chained call fails
        # with it, since what it was to be made on never existed.
        chained = [(entry["id"], False, failure, None) for entry in entries]
    for chained_id, ok, value, base in chained:
        _spawn_task(_finish_chained(chained_id, ok=ok, value=value, base=base))


def cancel_cell(id: str, *, quiet: bool = False) -> bool:
    task = CELL_TASKS.get(id)
    if task is None or task.done():
        cell_read(id)
        return False
    READ_CELLS.add(id)
    CELL_CAPTURES[id].interruption = "cancelled"
    if not quiet:
        running = [*named(id) for named in CELL_JOBS]
        if running:
            listed = "; ".join(f"{job} ({command[:200]})" for job, command in running)
            print(
                f"[cell {id} started jobs that the cancel leaves running, each "
                f"waking the session when it ends: {listed}. stop one through its "
                "handle (await job.stop()), or a local one with await jobs[id].stop()]"
            )
    if task is asyncio.current_task():
        # task.cancel() would land only once the cell returns, ending the
        # task cancelled instead of interrupted, and serve() with it.
        raise asyncio.CancelledError
    return task.cancel()


async def serve_job_stop(job_id: str) -> None:
    """Stop a background job or backgrounded cell on behalf of the port owner."""
    with BACKGROUNDED_LOCK:
        known = job_id in BACKGROUNDED
    if known:
        ok = cancel_cell(job_id, quiet=True)
        err = {} if ok else {"error": "cell already finished"}
        send({"type": "job_stop", "id": job_id, "ok": ok, **err})
        return
    answer: dict[str, object] = {
        "type": "job_stop",
        "id": job_id,
        "ok": False,
        "error": "job not found",
        "code": "not_found",
    }
    for handler in reversed(STOP_HANDLERS):
        try:
            res = await handler(job_id)
            if res is not None:
                answer = {"type": "job_stop", "id": job_id, **res}
                break
        except Exception as error:  # noqa: BLE001 -- translate stop handler failure into job_stop error reply
            answer = {
                "type": "job_stop",
                "id": job_id,
                "ok": False,
                "error": str(error).lower() or "could not stop job",
            }
            break
    send(answer)


def _int_field(record: dict[str, object], key: str) -> int:
    value = record.get(key)
    return value if isinstance(value, int) else 0


def _capture_of(entry: dict[str, object]) -> Capture:
    capture = entry["capture"]
    if not isinstance(capture, Capture):
        raise TypeError(f"expected Capture, got {type(capture).__name__}")
    return capture


def cell_job_record(entry: dict[str, object]) -> dict[str, object]:
    return {k: v for k, v in entry.items() if k not in ("capture", "source")} | {
        "bytes": _capture_of(entry).seen
    }


def live_background_cells() -> list[dict[str, object]]:
    with BACKGROUNDED_LOCK:
        return [
            {k: e[k] for k in ("id", "command", "started_at")}
            for e in BACKGROUNDED.values()
            if e["state"] == "running"
        ]


def record_backgrounded(capture: Capture, code: str, started_at: int) -> None:
    title = next(
        (s.lstrip("#").strip()[:120] for r in code.splitlines() if (s := r.strip())),
        "",
    )
    with BACKGROUNDED_LOCK:
        if capture.id in BACKGROUNDED:
            return
        BACKGROUNDED[capture.id] = {
            "id": capture.id,
            "command": title or "python cell",
            "source": code[:MAX_JOB_SOURCE],
            "state": "running",
            "exit_code": None,
            "timed_out": False,
            "service": False,
            "kind": "cell",
            "parent_id": None,
            "started_at": started_at,
            "ended_at": None,
            "capture": capture,
        }
        for k, v in list(BACKGROUNDED.items()):
            if len(BACKGROUNDED) > LIMITS["cell"] and v["state"] != "running":
                BACKGROUNDED.pop(k, None)


def normalize_job_record(r: dict[str, object]) -> dict[str, object]:
    pid = r.get("parent_id")
    if r.get("kind", "command") == "command" and isinstance(pid, str):
        with BACKGROUNDED_LOCK:
            p = BACKGROUNDED.get(pid)
            keep = p is not None and (
                r.get("state") == "exited" or p["state"] == "running"
            )
        if not keep:
            r["parent_id"] = None
    return r


def view_background_cells(msg: dict[str, object]) -> dict[str, object] | None:
    with BACKGROUNDED_LOCK:
        if msg["type"] == "job_list":
            entries = list(BACKGROUNDED.values())
            return {"ok": True, "jobs": [cell_job_record(e) for e in reversed(entries)]}
        job_id = msg.get("job")
        e = BACKGROUNDED.get(job_id) if isinstance(job_id, str) else None
    if e is None:
        return None
    raw_offset = msg.get("offset")
    offset = raw_offset if isinstance(raw_offset, int) else None
    raw_limit = msg.get("limit")
    if not isinstance(raw_limit, int):
        raise TypeError("limit must be an integer")
    s, n, t = albedo_output.read_window(
        _capture_of(e),
        offset,
        raw_limit,
        finished=e["state"] != "running",
    )
    return {
        "ok": True,
        "job": cell_job_record(e),
        "offset": s,
        "next_offset": n,
        "text": t,
        "source": e.get("source"),
    }


def _load_sidecar_jobs(sidecar: str, seen: set[str]) -> list[dict[str, object]]:
    with contextlib.suppress(OSError, ValueError):
        with pathlib.Path(sidecar).open() as f:
            raw = json.load(f)
        if isinstance(raw, dict) and isinstance(raw.get("jobs"), list):
            return [
                normalize_job_record(dict(i))
                for i in raw["jobs"]
                if isinstance(i, dict) and str(i.get("id")) not in seen
            ]
    return []


def _write_sidecar_jobs(sidecar: str, jobs: list[dict[str, object]]) -> None:
    jobs.sort(key=lambda r: _int_field(r, "started_at"), reverse=True)
    sidecar_dir = pathlib.Path(sidecar).parent
    sidecar_dir.mkdir(exist_ok=True, parents=True)
    fd, tmp = tempfile.mkstemp(dir=sidecar_dir, prefix=".jobs.")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump({"jobs": jobs[:100]}, f)
        pathlib.Path(tmp).replace(sidecar)
    except BaseException:
        with contextlib.suppress(OSError):
            pathlib.Path(tmp).unlink()
        raise


def save_backgrounded_jobs(path: str) -> list[dict[str, object]]:
    with BACKGROUNDED_LOCK:
        entries = [dict(e) for e in BACKGROUNDED.values() if e["state"] != "running"]
    saved: list[dict[str, object]] = []
    jobs: list[dict[str, object]] = []
    for e in entries:
        if p := _capture_of(e).persist():
            rec, tail = cell_job_record(e), p.get("tail")
            source = e.get("source")
            saved.append({**rec, "source": source} if isinstance(source, str) else rec)
            jobs.append(
                {
                    **rec,
                    **({"source": source} if isinstance(source, str) else {}),
                    "spill": p["spill"],
                    "spilled": p["spilled"],
                    "tail": base64.b64encode(tail).decode()
                    if isinstance(tail, bytes)
                    else None,
                }
            )
    sidecar = path + ".jobs.json"
    jobs += _load_sidecar_jobs(sidecar, {str(r["id"]) for r in jobs})
    if jobs:
        _write_sidecar_jobs(sidecar, jobs)
    return saved


def _dict_items(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        return []
    return [item for item in value if isinstance(item, dict)]


async def _call_job_view(
    handler: Callable[
        [dict[str, object]],
        dict[str, object] | None | Awaitable[dict[str, object] | None],
    ],
    message: dict[str, object],
) -> tuple[dict[str, object] | None, dict[str, object] | None]:
    try:
        raw = handler(message)
        res = await raw if inspect.isawaitable(raw) else raw
    except ValueError as error:
        return None, {"ok": False, "code": "invalid", "error": str(error)}
    except LookupError as error:
        return None, {"ok": False, "code": "lost", "error": str(error)}
    except Exception as error:  # noqa: BLE001 -- translate plugin job view failure into failed reply
        return None, {"ok": False, "code": "failed", "error": str(error).lower()}
    return res, None


async def serve_job_view(message: dict[str, object]) -> None:
    """Answer a `job_list` or `job_read` for the port owner: each plugin that runs
    jobs lists its own, and the first to know a job's id reads it."""
    listing = message["type"] == "job_list"
    jobs: list[dict[str, object]] = []
    answer: dict[str, object] = (
        {"ok": True}
        if listing
        else {"ok": False, "code": "not_found", "error": "job not found"}
    )
    for handler in (view_background_cells, *reversed(JOB_VIEWS)):
        res, error_answer = await _call_job_view(handler, message)
        if error_answer is not None:
            answer = error_answer
            break
        if res is None:
            continue
        if not listing:
            job_rec = res.get("job")
            if isinstance(job_rec, dict):
                res["job"] = normalize_job_record(job_rec)
            answer = res
            break
        jobs.extend(_dict_items(res.get("jobs")))
    if listing and answer["ok"]:
        answer["jobs"] = sorted(
            (normalize_job_record(dict(i)) for i in jobs),
            key=lambda i: (
                i.get("state") != "running",
                i.get("kind") != "cell",
                -_int_field(i, "started_at"),
            ),
        )[:100]
    send({**answer, "type": message["type"], "id": message["id"]})


def serve_event(message: dict[str, object]) -> None:
    """Run every handler a plugin registered for one daemon event, each in its
    own task: a handler that fails or hangs never holds up another, and the
    daemon gets no answer at all, since a handler reports back by host route."""
    name = message.get("name")
    if isinstance(name, str):
        for handler in list(EVENT_HANDLERS.get(name, ())):
            _spawn_task(serve_event_handler(handler, message))


async def serve_event_handler(
    handler: Callable[[dict[str, object]], Awaitable[None]],
    message: dict[str, object],
) -> None:
    """One event handler; its failure is logged here, off the loop and off the
    other handlers, which keeps an event frame's mistake from ending a cell."""
    try:
        await handler(message)
    except Exception as error:  # noqa: BLE001 -- isolate event handler failure from loop and other handlers
        name = getattr(handler, "__qualname__", repr(handler))
        print(
            f"[event {message.get('name')!r} handler {name} failed: "
            f"{type(error).__name__}: {error}]",
            file=sys.stderr,
        )


def called_bindings(source: str) -> list[str]:
    """The injected bindings a cell's code calls, as dotted names such as
    `files.find` or `run`, sorted; the loop compares them across steps."""
    try:
        tree = ast.parse(source)
    except SyntaxError, ValueError:
        return ["syntax_error"]
    names: set[str] = set()
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        parts: list[str] = []
        target = node.func
        while isinstance(target, ast.Attribute):
            parts.append(target.attr)
            target = target.value
        if (
            isinstance(target, ast.Name)
            and (target.id in INJECTED or target.id == "open")
            and not target.id.startswith("_")
        ):
            names.add(".".join([target.id, *reversed(parts)][:3]))
    return sorted(names)[:64]


def deliver_trace(capture: Capture, source: str | None = None) -> None:
    payload = capture.trace.finish()
    if source is not None:
        payload["calls"] = called_bindings(source)
    send({"type": "trace", "id": capture.id, "trace": payload})
    capture.trace.release()


def cell_read(id: str) -> None:
    task = CELL_TASKS.get(id)
    if id in BACKGROUND_RESULTS or (task is not None and task.done()):
        READ_CELLS.add(id)
    BACKGROUND_RESULTS.pop(id, None)
    if id in NOTICED:
        NOTICED.discard(id)
        CELL_NOTICES.poke()


def first_line(code: str) -> str:
    """The cell's first line that is not blank or a comment, for one-line displays."""
    for line in code.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            return stripped[:200]
    return "python cell"


def unjournaled(result: dict[str, object]) -> str:
    return "" if result.get("journaled", True) else ", result not journaled"


def _format_cell_announcement(batch: dict[str, dict[str, object]]) -> tuple[str, str]:
    display = "\n".join(
        (
            f"cell finished (status={result['status']}"
            f"{unjournaled(result)}, ran {result['duration']}s): "
            f"{result['summary']}"
        )
        for result in batch.values()
    )
    listed = "; ".join(
        (
            f"{id}: status={result['status']}{unjournaled(result)}, "
            f"ran {result['duration']}s"
        )
        for id, result in batch.items()
    )
    text = (
        "<system-note>background python cells finished: "
        + listed
        + ". output.read(id) reads the output and await cells.info(id) reads "
        f"the status; {albedo_notices.IDLE}</system-note>"
    )
    return display, text


async def _deliver_cell_announcement(
    batch: dict[str, dict[str, object]], display: str, text: str
) -> str | None:
    posted = albedo_notices.key()
    while True:
        try:
            await host(
                "cells.completed",
                {"key": posted, "display": display, "text": text},
            )
        except Exception as error:  # noqa: BLE001 -- retry unknown daemon errors and preserve batch on failure
            # The daemon may have stored it before the call broke off; the
            # same key stores it once.
            if getattr(error, "code", "") == "unknown":
                await asyncio.sleep(2)
                continue
            for id in batch:
                capture = ARCHIVES.get(id)
                if capture is not None:
                    capture.write(f"\n[completion notice not delivered: {error}]\n")
            return None
        else:
            return posted


async def announce_cells() -> None:
    while BACKGROUND_RESULTS:
        batch = dict(BACKGROUND_RESULTS)
        display, text = _format_cell_announcement(batch)
        posted = await _deliver_cell_announcement(batch, display, text)
        # A cell read while the notice was being stored left these already.
        unread = [id for id in batch if id in BACKGROUND_RESULTS]
        for id in batch:
            BACKGROUND_RESULTS.pop(id, None)
        if posted is not None:
            NOTICED.update(unread)
            CELL_NOTICES.watch(
                host, posted, lambda batch=list(batch): not NOTICED.intersection(batch)
            )
            if len(unread) < len(batch):
                CELL_NOTICES.poke()


def stop_cell_threads() -> int:
    """albedo_memory.stop_cell_threads, sparing the queue of asyncio.to_thread's
    pool, where the kernel's own calls wait. Returns how many threads were hit."""
    hit, cancelled = albedo_memory.stop_cell_threads(
        getattr(LOOP, "_default_executor", None)
    )
    ENDED_WAITS[1] += cancelled
    return hit


async def stop_threads() -> bool:
    """Stops the threads still running cell code before a cell the memory cap
    interrupted reports, so the next cell does not start while they grow.
    With the kernel back under its cap, one still running past STOP_WAIT is
    left to the guard. True when some still run RESTART_AFTER on with the
    kernel past its cap: neither the stop nor the guard's unblocking reaches
    them (blocked in a C call other than a socket read, or catching
    BaseException), so the kernel must restart."""
    began = LOOP.time()
    while stop_cell_threads():
        waited = LOOP.time() - began
        if waited >= albedo_memory.STOP_WAIT and not over_cap():
            return False
        if waited >= albedo_memory.RESTART_AFTER:
            return True
        # The interrupt's queued cancellation lands here when its SIGINT
        # already ended a synchronous cell: the wait goes on.
        with contextlib.suppress(asyncio.CancelledError):
            await asyncio.sleep(albedo_memory.INTERVAL / 5)
    return False


def unblocked_note() -> str:
    """What stopping the interrupted cell's threads ended since the last
    note; "" when that was nothing."""
    shut, cancelled = ENDED_WAITS
    ENDED_WAITS[:] = 0, 0
    ended = [
        f"cancelled {cancelled} task(s) queued in its thread pools"
        if cancelled
        else "",
        f"shut down {shut} socket(s) its threads were still blocked on"
        f" {albedo_memory.STOP_WAIT:g} s later"
        if shut
        else "",
    ]
    if not any(ended):
        return ""
    stopped = " and ".join(filter(None, ended))
    return (
        f"\n[to stop this cell's threads the kernel {stopped}."
        " Submit again or reconnect for what is still needed.]\n"
    )


def over_cap() -> bool:
    return (albedo_memory.footprint() or 0) > albedo_memory.LIMIT


RESTARTING = (
    "so the kernel is restarting: albedo ends it and its jobs, and the next cell"
    " starts a fresh kernel that restores {kept}; check side effects before"
    " rerunning anything."
)
# How long the owner may take to say where the session keeps its namespace.
STATE_PATH_WAIT = 5.0
# A backgrounded cell's result reaches no caller the owner could hold it for.
STAYING = (
    "and nothing can replace the kernel from a backgrounded cell: /kernel restart,"
    " which the user runs, replaces it now, and a session recycles a kernel past"
    " its cap when it rests."
)


async def _snapshot_for_restart() -> dict[str, object]:
    path = await asyncio.wait_for(host("session.state", {}), STATE_PATH_WAIT)
    if not isinstance(path, str):
        raise LookupError("the session has no state file")  # noqa: TRY004
    # Past the cap already: the save needs room to serialise.
    with albedo_memory.headroom():
        state = snapshot(path)
    if "error" in state:
        raise RuntimeError(str(state["error"]))
    return state


async def save_for_restart() -> str:
    """Saves the namespace where the session keeps it, before the owner
    replaces a kernel held past its cap, so the fresh kernel restores what this
    one holds. Returns what the fresh kernel restores, for RESTARTING."""
    try:
        state = await _snapshot_for_restart()
    except Exception as error:  # noqa: BLE001 -- report snapshot failure in restart notice instead of aborting
        return (
            "the variables last saved to disk (saving them now failed:"
            f" {fault_description(error)})"
        )
    raw_skipped = state.get("skipped")
    skipped = [
        name
        for entry in (raw_skipped if isinstance(raw_skipped, list) else ())
        if isinstance(entry, dict) and isinstance(name := entry.get("name"), str)
    ]
    return "the variables this one holds, saved just now" + (
        f" (not saved: {', '.join(skipped[:10])})" if skipped else ""
    )


def held_note(outcome: str) -> str:
    return (
        f"\n[threads this cell started still ran {albedo_memory.RESTART_AFTER:g} s"
        " after the cap interrupted it (blocked in a C call other than a socket read,"
        f" or catching BaseException) and keep the kernel past its cap, {outcome}]\n"
    )


def _record_cell_error(
    error: BaseException,
    capture: Capture,
    code: str,
    tail: contextlib.ExitStack,
) -> str:
    raw_failed = getattr(error, "_albedo_cell_id", capture.id)
    failed = raw_failed if isinstance(raw_failed, str) else capture.id
    if isinstance(error, MemoryError):
        # The kernel must still be able to report: room above the limit
        # until the result is built.
        _ = tail.enter_context(albedo_memory.headroom())
    capture.write(cell_traceback(error))
    if getattr(error, "_albedo_unstarted", False):
        reason = degenerate_reason(code)
        if reason is not None:
            capture.write(
                "\n[albedo: this cell failed to compile before any code ran, "
                "so no files or variables were changed. The cell source "
                f"contains corrupted output ({reason}). "
                "Do not repair this cell in place or patch string literals "
                "with regexes inside the cell; write a new, short cell "
                "(<40 lines) and verify the result.]\n"
            )
    return failed


def _bookkeep_after_cell(capture: Capture, code: str, *, stuck: bool) -> None:
    try:
        moved = albedo_spill.relieve(NAMESPACE, INJECTED)
    except BaseException as error:  # noqa: BLE001 -- spill relief failure must not lose cell output
        moved = f"[large values were not moved to disk: {fault_description(error)}]\n"
    if moved:
        capture.write("\n" + moved)
    elif capture.interruption != "memory":
        # The cap's own note, or the move's, already says where memory stands.
        with contextlib.suppress(BaseException):  # noqa: AL010 -- near-cap memory note is best effort
            began_at = CELL_STARTS.get(capture.id, (0, 0.0))[0]
            near = albedo_spill.near_cap(NAMESPACE, INJECTED, began_at)
            if near:
                capture.write("\n" + near)
    if stuck and over_cap() and stop_cell_threads():
        HELD_PAST_CAP.add(capture.id)
    try:
        deliver_trace(capture, code)
    except BaseException as error:  # noqa: BLE001 -- trace delivery failure must not abort cell finalization
        capture.write(
            f"\n[file-change trace not delivered: {fault_description(error)}]\n"
        )


async def execute_cell(
    message: albedo_api.Execute,
    capture: Capture,
    on_started: Callable[[], None] | None = None,
) -> dict[str, object]:
    token = CELL.set(capture)
    status, value, failed = "ok", "", None
    stuck = False
    tail = contextlib.ExitStack()
    began = LOOP.time()
    _ = swap_sink(capture)
    try:
        if capture.interruption:
            raise asyncio.CancelledError
        result = await evaluate(
            message["code"],
            capture.id,
            durable=message.get("durable", False),
            on_started=on_started,
        )
        if result is not None:
            value = show(result)
    except KeyboardInterrupt, asyncio.CancelledError, albedo_memory.CellMemoryCap:
        status = "interrupted"
        if capture.interruption == "deadline":
            capture.write("\n[cell deadline exceeded; execution interrupted]\n")
        elif capture.interruption == "memory":
            stuck = await stop_threads()
            used = albedo_memory.footprint() or 0
            capture.write(
                "\n[kernel memory passed its cap: "
                f"{albedo_memory.mebibytes(used)} held, "
                f"cap {albedo_memory.mebibytes(albedo_memory.LIMIT)}; "
                "execution interrupted. The namespace is kept: "
                "del large variables, gc.collect(), or work in smaller pieces.]\n"
            )
            capture.write(unblocked_note())
    except BaseException as error:  # noqa: BLE001 -- record any user cell failure as cell error outcome
        status = "error"
        failed = _record_cell_error(error, capture, message["code"], tail)
    finally:
        _ = swap_sink(None)
        CELL.reset(token)
    try:
        # The cell's code has finished; what follows is optional bookkeeping, and
        # its failure (even an interrupt arriving now) must not replace the
        # cell's status or end the kernel.
        _bookkeep_after_cell(capture, message["code"], stuck=stuck)
        # A notice this cell made old news is withdrawn before its result goes.
        await albedo_notices.settle()
        result = {
            "type": "done",
            "id": capture.id,
            "status": status,
            "duration": round(LOOP.time() - began, 3),
            "output": capture.preview(status) + capture.spill_note(),
            "value": value,
            "truncated": capture.seen > CELL_PREVIEW,
            "images": result_images(capture),
            "failed": failed,
        }
        tail.close()
    except BaseException as error:  # noqa: BLE001 -- fall back to failed_outcome if result assembly fails
        return failed_outcome(capture, error)
    else:
        return result


def _append_background_notes(
    cell_id: str, done: dict[str, object], capture: Capture
) -> None:
    if done["value"]:
        capture.write("\n[result]\n" + str(done["value"]) + "\n")
        reread_output(done, capture)
    if cell_id in HELD_PAST_CAP:
        HELD_PAST_CAP.discard(cell_id)
        capture.write(held_note(STAYING))
        reread_output(done, capture)


async def finish_background(
    message: albedo_api.Execute, task: asyncio.Task[dict[str, object]]
) -> None:
    _ = await asyncio.wait({task})
    capture = ARCHIVES[message["id"]]
    done = cell_outcome(task, capture)
    try:
        _append_background_notes(message["id"], done, capture)
    except BaseException as error:  # noqa: BLE001 -- keep background result if note formatting fails
        done["output"] = str(done.get("output", "")) + (
            "\n[background result formatting failed: "
            + fault_description(error)
            + "]\n"
        )
    # Commit before the wake, so cells.info/read see the terminal outcome.
    journaled = True
    if message.get("durable", False):
        failure = await journal_result(message["id"], done)
        if failure is not None:
            journaled = False
            warning = (
                f"\n[cell result could not be journaled: {failure}. Its durable "
                "outcome is unconfirmed; this result lives only in this kernel, "
                "so a kernel restart may lose it]\n"
            )
            try:
                capture.write(warning)
                reread_output(done, capture)
            except BaseException as error:  # noqa: BLE001 -- keep background result if warning append fails
                done["output"] = str(done.get("output", "")) + (
                    "\n[background result formatting failed: "
                    + fault_description(error)
                    + "]\n"
                )
            if warning not in str(done["output"]):
                done["output"] = str(done["output"]) + warning
    else:
        send(done)
    retain_cell_result(message["id"], done)
    if message["id"] in READ_CELLS:
        READ_CELLS.discard(message["id"])
        return
    BACKGROUND_RESULTS[message["id"]] = {
        **done,
        "summary": first_line(message["code"]),
        "journaled": journaled,
    }
    if STATE.cell_announcer is None or STATE.cell_announcer.done():
        STATE.cell_announcer = LOOP.create_task(announce_cells())


async def journal_result(id: str, done: dict[str, object]) -> str | None:
    """Record a durable cell's result through `cells.finish`: None once the
    journal holds an outcome for the cell, this one or one recorded earlier,
    else why it does not. A call the daemon restarted under may or may not
    have committed, so it is sent once more, which commits or finds it did."""
    retried = False
    while True:
        try:
            _ = await host("cells.finish", {"id": id, "outcome": done})
        except WorkError as error:
            if error.code == "finished":
                return None
            if error.code != "unknown" or retried:
                return str(error)
            retried = True
            resend_clips(done)
        except Exception as error:  # noqa: BLE001 -- return host RPC error text when journaling fails
            return str(error)
        else:
            return None


def reread_output(done: dict[str, object], capture: Capture) -> None:
    """Refresh a finished result's output after more was written to its capture."""
    done["output"] = capture.preview(str(done["status"])) + capture.spill_note()
    done["truncated"] = capture.seen > CELL_PREVIEW


def own_resources() -> tuple[set[threading.Thread], set[int]]:
    """Threads and descriptors that are the kernel's own, not work it holds."""
    threads: set[threading.Thread] = set()
    descriptors: set[int] = set()
    link = STATE.link
    if isinstance(link, albedo_link.SocketLink):
        threads, descriptors = link.resources()
    # A snapshot stays open while values in it are unread.
    return threads, descriptors | NAMESPACE.descriptors()


def recheck_work() -> None:
    STATE.recheck = None
    publish_work()


def publish_work() -> None:
    quiet = STATE.quiescence is not None and STATE.quiescence.ready()
    bg_cells = live_background_cells()
    bg_key = tuple(
        (str(e["id"]), str(e["command"]), _int_field(e, "started_at")) for e in bg_cells
    )
    observation = (len(CELL_TASKS), quiet, albedo_memory.bloated(), bg_key)
    if not quiet and not CELL_TASKS and STATE.recheck is None:
        # A finishing cell's own task and timer thread are still unwinding;
        # sample again soon instead of waiting for the periodic refresh.
        STATE.recheck = LOOP.call_later(0.05, recheck_work)
    if observation != STATE.last_work:
        STATE.last_work = observation
        send(
            {
                "type": "cells",
                "live": observation[0],
                "background_cells": bg_cells,
                "quiescent": quiet,
                "bloated": observation[2],
            }
        )


def refresh_work() -> None:
    publish_work()
    LOOP.call_later(1.0, refresh_work)


def cell_outcome(
    task: asyncio.Task[dict[str, object]], capture: Capture
) -> dict[str, object]:
    """The finished cell task's done frame. A task that raised anyway still
    ends its cell, as an error naming the fault, so the cell's bookkeeping
    clears and the kernel goes on serving."""
    try:
        return task.result()
    except BaseException as error:  # noqa: BLE001 -- convert unexpected cell task exception into failed_outcome
        return failed_outcome(capture, error)


def fault_description(error: BaseException) -> str:
    try:
        return repr(error)
    except BaseException:  # noqa: BLE001 -- user exception __repr__ may fail during finalization
        return "unprintable finalization error"


def failed_outcome(capture: Capture, error: BaseException) -> dict[str, object]:
    started = CELL_STARTS.get(capture.id)
    return {
        "type": "done",
        "id": capture.id,
        "status": "error",
        "duration": round(time.monotonic() - started[1], 3) if started else 0.0,
        "output": (
            f"[the kernel could not finish cell {capture.id}: "
            f"{fault_description(error)}; "
            f"output.read({capture.id!r}) reads what it printed]\n"
        ),
        "value": "",
        "truncated": False,
        "images": [],
        "failed": capture.id,
    }


def _trim_finished_images() -> None:
    budget = FINISHED_IMAGE_BYTES
    for result in reversed(FINISHED.values()):
        raw_images = result.get("images")
        images = raw_images if isinstance(raw_images, list) else []
        budget -= sum(len(image) for image in images if isinstance(image, str))
        if budget < 0 and images:
            result["images"] = []
            result["output"] = (
                f"{result['output']}\n"
                f"[{len(images)} image(s) not kept for a replayed result]"
            )


def _mark_backgrounded_exited(
    id: str, done: dict[str, object], capture: Capture | None
) -> None:
    with BACKGROUNDED_LOCK:
        if (entry := BACKGROUNDED.get(id)) and entry["state"] == "running":
            status = done.get("status")
            entry.update(
                state="exited",
                ended_at=int(time.time() * 1000),
                timed_out=capture is not None and capture.interruption == "deadline",
                exit_code=0
                if status == "ok"
                else (None if status == "interrupted" else 1),
            )


def retain_cell_result(id: str, done: dict[str, object]) -> None:
    FINISHED[id] = done
    _ = CLAIMS.pop(id, None)
    while len(FINISHED) > FINISHED_LIMIT:
        old, _ = FINISHED.popitem(last=False)
        BACKGROUND_RESULTS.pop(old, None)
        READ_CELLS.discard(old)
    _trim_finished_images()
    EXECUTING.discard(id)
    CELL_TASKS.pop(id, None)
    CELL_CAPTURES.pop(id, None)
    CELL_STARTS.pop(id, None)
    capture = ARCHIVES.get(id)
    if capture is not None:
        capture.finish()
        capture.clear_images()
        remember(capture)
    _mark_backgrounded_exited(id, done, capture)
    publish_work()


def cell_timers(
    capture: Capture,
    code: str,
    task: asyncio.Task[dict[str, object]],
    timeout_ms: int,
) -> tuple[
    threading.Event,
    threading.Event,
    threading.Lock,
    asyncio.Future[None],
    albedo_alarms.Alarm,
    Callable[[], None],
]:
    began, started_wall = time.monotonic(), int(time.time() * 1000)
    detached = threading.Event()
    settled = threading.Event()
    response_lock = threading.Lock()
    released: asyncio.Future[None] = LOOP.create_future()

    def background() -> None:
        with response_lock:
            if settled.is_set() or task.done() or detached.is_set():
                return
            detached.set()
            record_backgrounded(capture, code, started_wall)
            send(background_reply(capture))
        LOOP.call_soon_threadsafe(publish_work)
        LOOP.call_soon_threadsafe(released.set_result, None)

    def claim() -> dict[str, object]:
        """The cell's done frame for a daemon that lost its call; one still
        running goes on in the background, as if past BACKGROUND_SECONDS."""
        ran = time.monotonic() - began
        with response_lock:
            if detached.is_set():
                return background_reply(capture, ran)
            if settled.is_set() or task.done():
                return cell_outcome(task, capture)
            detached.set()
            record_backgrounded(capture, code, started_wall)
        LOOP.call_soon_threadsafe(publish_work)
        LOOP.call_soon_threadsafe(released.set_result, None)
        return background_reply(capture, ran)

    CLAIMS[capture.id] = claim

    # Alarms also fire while synchronous cell code occupies the asyncio loop.
    background_timer = albedo_alarms.Alarm(background)
    deadline_timer = albedo_alarms.deadlines.after(
        timeout_ms / 1000,
        lambda: receive({"type": "interrupt", "id": capture.id, "reason": "deadline"}),
    )
    task.add_done_callback(lambda _: deadline_timer.cancel())

    def start_background() -> None:
        with response_lock:
            if not settled.is_set() and not task.done():
                _ = albedo_alarms.backgrounds.arm(background_timer, BACKGROUND_SECONDS)

    return (
        detached,
        settled,
        response_lock,
        released,
        background_timer,
        start_background,
    )


def _cell_limit_reply(cell_id: str) -> dict[str, object]:
    return {
        "type": "done",
        "id": cell_id,
        "status": "error",
        "duration": 0,
        "output": (
            "16 cells are still running; cancel an unused cell with "
            "await cells.cancel(id), or end your turn and wait for "
            "completion."
        ),
        "value": "",
        "truncated": False,
        "images": [],
    }


async def _finish_foreground_cell(
    capture: Capture, task: asyncio.Task[dict[str, object]]
) -> None:
    done = cell_outcome(task, capture)
    if capture.id in HELD_PAST_CAP:
        # The owner ends this kernel before the caller hears the result.
        kept = await save_for_restart()
        capture.write(held_note(RESTARTING.format(kept=kept)))
        reread_output(done, capture)
        done["restart"] = True
    retain_cell_result(capture.id, done)
    READ_CELLS.discard(capture.id)
    send(done)


async def _serve_execute(message: albedo_api.Execute) -> None:
    capture = Capture(
        message["id"],
        text_only=message.get("text_only", False),
        media=tuple(message.get("media", [])),
        max_fps=message.get("max_fps"),
        clip_room=message.get("clip_room"),
        max_clip_bytes=message.get("max_clip_bytes", MAX_CLIP_BYTES),
    )
    capture.trace.snapshots = message.get("snapshots", False)
    capture.interruption = ""
    remember(capture)
    interrupted = INTERRUPTS.pop(capture.id, None)
    if len(CELL_TASKS) >= LIMITS["cell"]:
        done = _cell_limit_reply(capture.id)
        retain_cell_result(capture.id, done)
        send(done)
        return
    arm_holder: list[Callable[[], None] | None] = [None]

    def arm_cell(
        holder: list[Callable[[], None] | None] = arm_holder,
    ) -> None:
        if holder[0] is not None:
            holder[0]()

    task = LOOP.create_task(execute_cell(message, capture, arm_cell))
    CELL_TASKS[capture.id] = task
    CELL_CAPTURES[capture.id] = capture
    CELL_STARTS[capture.id] = (albedo_memory.footprint() or 0, time.monotonic())
    publish_work()
    if interrupted is not None:
        capture.interruption = interrupted
    (
        detached,
        settled,
        response_lock,
        released,
        background_timer,
        arm_holder[0],
    ) = cell_timers(capture, message["code"], task, message.get("timeout_ms", 300_000))
    _ = await asyncio.wait({task, released}, return_when=asyncio.FIRST_COMPLETED)
    with response_lock:
        settled.set()
        background_timer.cancel()
        is_background = detached.is_set()
    if is_background:
        watch_output(capture.id, lambda id=capture.id: cell_read(id))
        _spawn_task(finish_background(message, task))
    else:
        await _finish_foreground_cell(capture, task)


async def serve() -> None:
    while True:
        message = await QUEUE.get()
        if message["type"] != "execute":
            send(state_reply(message))
            continue
        await _serve_execute(message)


def background_reply(
    capture: Capture, ran: float = BACKGROUND_SECONDS
) -> dict[str, object]:
    return {
        "type": "done",
        "id": capture.id,
        "status": "backgrounded",
        "duration": round(ran, 3),
        "output": capture.preview("ok")
        + capture.spill_note()
        + (
            f"\n[cell {capture.id} is still running in the background. "
            "the session will wake automatically when it finishes; give the user a "
            "short status report and end your turn instead of polling or sleeping, "
            "or do other work without changing variables this cell uses.]\n"
        ),
        "value": "",
        "truncated": capture.seen > CELL_PREVIEW,
        # The daemon reads these receipts when the cell finishes, not when it
        # backgrounds.
        "images": [
            image
            for image in result_images(capture)
            if not (isinstance(image, dict) and "host_media" in image)
        ],
    }


def flush(timeout: float) -> None:
    """Give the owner a moment to attach and take what we sent, before a
    detached kernel that failed to start leaves."""
    link = STATE.link
    if isinstance(link, albedo_link.SocketLink):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline and (
            not link.attached() or link.outbox.entries
        ):
            time.sleep(0.02)


def _parse_modules(raw: str) -> list[str]:
    parsed = json.loads(raw)
    if not isinstance(parsed, list):
        raise TypeError("kernel module list must be a JSON list of strings")
    modules: list[str] = []
    for item in parsed:
        if not isinstance(item, str):
            raise TypeError("kernel module list must be a JSON list of strings")
        modules.append(item)
    return modules


def open_link(argv: list[str]) -> list[str]:
    """Stdio for `kernel.py <modules>`; a socket for `kernel.py --run <dir> <modules>`,
    whose bridge writes the attach token on our stdin. Returns the module list."""
    if argv[1:2] != ["--run"]:
        STATE.link = albedo_link.StdioLink()
        return _parse_modules(argv[1])
    STATE.run_dir = argv[2]
    token = sys.stdin.buffer.readline().decode().strip()
    STATE.link = albedo_link.SocketLink(
        STATE.run_dir,
        token,
        hello,
        bundle=albedo_bundle.digest(),
        grace=FIRST_ATTACH_GRACE,
        attached=attached,
    )
    return _parse_modules(argv[3])


_LAZY_PRELOADED = frozenset({"shutil"})
PRELOADED = {
    name: globals()[name] if name in _LAZY_PRELOADED else importlib.import_module(name)
    for name in (
        "asyncio",
        "base64",
        "collections",
        "datetime",
        "functools",
        "hashlib",
        "itertools",
        "json",
        "math",
        "os",
        "re",
        "shutil",
        "sys",
        "textwrap",
        "time",
    )
}


def session_builtins(bindings: dict[str, object]) -> dict[str, object]:
    """Python's builtins plus the common standard-library modules and the
    injected bindings. Standard-library modules may be shadowed and `del`
    reveals them again; injected tool bindings are locked in cell globals."""
    return vars(builtins) | PRELOADED | {"Path": pathlib.Path} | bindings


class Bindings(ModuleType):
    """`import albedo` and `from albedo import files` answer the injected
    bindings, for code written as if they were a library."""

    def __init__(self, bindings: dict[str, object]) -> None:
        super().__init__("albedo", "The tool bindings every cell already has.")
        self.bindings = bindings

    @override
    def __getattr__(self, name: str) -> object:
        try:
            return self.bindings[name]
        except KeyError:
            raise AttributeError(f"albedo has no binding {name!r}") from None

    @override
    def __dir__(self) -> list[str]:
        return sorted(self.bindings)


class CellMain(ModuleType):
    """`sys.modules['__main__']` over the cell namespace, so `import __main__`
    and `pickle` resolve cell definitions instead of the harness module."""

    @property
    @override
    def __dict__(self) -> dict[str, object]:  # type: ignore[override]
        return NAMESPACE

    @override
    def __getattr__(self, name: str) -> object:
        try:
            return NAMESPACE[name]
        except KeyError:
            raise AttributeError(
                f"module '__main__' has no attribute {name!r}"
            ) from None

    @override
    def __setattr__(self, name: str, value: object) -> None:
        NAMESPACE[name] = value

    @override
    def __delattr__(self, name: str) -> None:
        try:
            del NAMESPACE[name]
        except KeyError:
            raise AttributeError(
                f"module '__main__' has no attribute {name!r}"
            ) from None

    @override
    def __dir__(self) -> list[str]:
        return sorted(NAMESPACE)


def _configure_runtime() -> None:
    # Beside the run directories: $ALBEDO_HOME/output, ~/.albedo-remote/output.
    # A shared /tmp directory another user created would refuse every spill.
    albedo_capture.prune_spills(
        str(pathlib.Path(STATE.run_dir).parent.parent / "output")
        if STATE.run_dir is not None
        else str(pathlib.Path.home() / ".albedo-remote" / "output")
        if os.environ.get("ALBEDO_REMOTE_TARGET")
        else str(pathlib.Path(tempfile.gettempdir()) / "albedo-output")
    )
    null_fd = os.open(os.devnull, os.O_RDONLY)
    try:
        _ = os.dup2(null_fd, 0)
    finally:
        if null_fd != 0:
            os.close(null_fd)
    read_fd, write_fd = os.pipe()
    _ = os.dup2(write_fd, 1)
    _ = os.dup2(write_fd, 2)
    os.close(write_fd)
    os.set_blocking(read_fd, False)
    STATE.native_fd = read_fd
    remember(STATE.native)
    sys.stdin = pathlib.Path(os.devnull).open()  # noqa: SIM115
    sys.stdout = sys.stderr = Stream()
    threading.Thread(target=native_output, args=(read_fd,), daemon=True).start()
    threading.Thread(target=reader, daemon=True).start()
    if STATE.run_dir is not None:
        threading.Thread(target=watch, daemon=True).start()
    threading.Thread(target=guard_memory, daemon=True).start()
    albedo_alarms.start()
    if STATE.run_dir is not None:
        with contextlib.suppress(OSError):
            STATE.death_fd = os.open(
                pathlib.Path(STATE.run_dir) / "kernel.log",
                os.O_WRONLY | os.O_CREAT | os.O_APPEND,
                0o600,
            )
            faulthandler.enable(STATE.death_fd)
    _ = signal.signal(signal.SIGINT, interrupt)
    _ = signal.signal(signal.SIGTERM, fatal_signal)
    _ = signal.signal(signal.SIGHUP, fatal_signal)
    albedo_shell.install()  # refusals precede observational audit hooks
    albedo_trace.install(CELL.get)


def _build_python_api(modules: Sequence[str]) -> albedo_api.PythonApi:
    return albedo_api.PythonApi(
        version=2,
        loop=LOOP,
        host=host,
        host_now=host_now,
        HostError=WorkError,
        forget_output=forget_output,
        capture=background_capture,
        preview=PREVIEW,
        send=send,
        on_shutdown=CLEANUP.append,
        background_handle=HANDLES.append,
        modules=modules,
        watch_output=watch_output,
        attach_media=attach_media,
        attach_image=attach_media,
        require_images=require_images,
        active_media_cell=active_media_cell,
        attach_host_media=attach_host_media,
        on_stop_job=STOP_HANDLERS.append,
        cell=current_cell,
        on_cell_jobs=CELL_JOBS.append,
        on_job_view=JOB_VIEWS.append,
        on_event=lambda name, handler: EVENT_HANDLERS.setdefault(name, []).append(
            handler
        ),
        owns_resources=RESOURCE_OWNERS.append,
        bounded=bounded,
        namespace=NAMESPACE,
        on_attach=ATTACH_HOOKS.append,
        on_state=lambda name, save, restore: STATE_HOOKS.update(
            {name: (save, restore)}
        ),
    )


def _finalize_startup() -> None:
    # Set the allocation limit only now: it is measured from the current
    # address space, and plugin imports grow that space after startup.
    # Measured earlier, the limit left a cell no room for its own imports
    # and a worker thread's stack on top of the memory it allocates.
    _ = albedo_memory.install()
    # Match an interactive Python session only after loading trusted plugins.
    sys.path[0] = ""
    # Plugin bindings and session objects are rebuilt on every start, never saved.
    INJECTED.update(NAMESPACE)
    bindings = {
        name: value for name, value in NAMESPACE.items() if not name.startswith("_")
    }
    NAMESPACE["__builtins__"] = session_builtins(bindings)
    NAMESPACE.protected.update(bindings)
    sys.modules["albedo_cells"] = sys.modules[__name__]
    sys.modules["__main__"] = CellMain("__main__")
    sys.modules["albedo"] = Bindings(bindings)
    # Declare our own process group; a group we do not lead is never the
    # supervisor's target.
    pgid = os.getpgid(0)
    send(
        {
            "type": "ready",
            "pid": os.getpid(),
            "pgid": pgid if pgid == os.getpid() else None,
            "leader": albedo_proc.leader_token(os.getpid()),
        }
    )
    READY.set()


def main() -> None:
    if os.getpgrp() != os.getpid():
        os.setsid()
    modules = open_link(sys.argv)
    _configure_runtime()
    api = _build_python_api(modules)
    NAMESPACE.update(
        cells=Cells(),
        output=Output(),
        show_image=show_image,
        show_media=show_media,
        display=display,
        parallel=parallel,
        end_turn=end_turn,
        no_reply=no_reply,
    )
    try:
        LOOP.run_until_complete(albedo_api.load_plugins(modules, api, NAMESPACE))
    except Exception as error:  # noqa: BLE001 -- report plugin load failure as startup_error before exiting
        send({"type": "startup_error", "message": str(error)})
        flush(5.0)
        die()
        return
    _finalize_startup()
    task = LOOP.create_task(serve())
    # Release eligibility is for the local owner; a remote kernel's stdio link
    # has nobody reading it, and the timer would wake it every second.
    if STATE.run_dir is not None:
        STATE.quiescence = albedo_quiescence.Quiescence(
            LOOP, RESOURCE_OWNERS, own_resources
        )
        LOOP.call_soon(refresh_work)
    while not task.done():
        try:
            LOOP.run_until_complete(task)
        except KeyboardInterrupt:
            if STATE.interrupt_capture is not None:
                running = CELL_TASKS.get(STATE.interrupt_capture.id)
                if running is not None:
                    _ = running.cancel()
    die()


if __name__ == "__main__":
    main()
