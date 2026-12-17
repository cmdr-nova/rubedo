"""Remote owner tool invocation, live-reference retention, and output mirroring."""

import asyncio
import collections
import dataclasses
import inspect
import secrets
import traceback
from collections.abc import Callable, Coroutine, Mapping, Sequence
from typing import NoReturn

import albedo_api
import albedo_link
from albedo_capture import PREVIEW, Capture
from albedo_values import Unencodable, decode, encode

LIVE_LIMIT = 64  # live references retained for the owner; LRU beyond that
MIRROR_INTERVAL = 0.15  # seconds between output-tail mirror frames while data flows
MIRROR_TAIL = PREVIEW  # the same bounded tail window as a local job
# One invoke reply's value, encoded. The frame guard is 8 MiB; the rest holds
# the envelope and a job's mirrored state (its escaped tail). A job's whole
# read is at most 1 MiB, which JSON escapes to at most 6 MiB (\u0000 for each
# control byte), so it crosses whole, as it reads locally.
MAX_RESULT_BYTES = albedo_link.MAX_FRAME - 1024 * 1024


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


def _method(base: object, name: str) -> object:
    """The attribute path `name` names on a live or pending object."""
    parts = name.split(".") if name else []
    if not all(part.isidentifier() and not part.startswith("_") for part in parts):
        raise ValueError(f"unaddressable owner invoke: {name!r}")
    call = base
    for part in parts:
        call = getattr(call, part)
    return call


def _failed_reply(call_id: str, error: BaseException) -> dict[str, object]:
    if isinstance(error, asyncio.CancelledError):
        # The owner cancelled its wait; the remote effect may continue, and the
        # live reference (a running job, for instance) stays addressable.
        return {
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


class OwnerInvoker:
    """Serve remote owner invoke requests over the kernel namespace and handles."""

    def __init__(
        self,
        *,
        namespace: Mapping[str, object],
        handles: Sequence[type[object]],
        spawn: Callable[[Coroutine[object, object, None]], asyncio.Task[None]],
        send_invoked: Callable[[dict[str, object]], None],
        send_mirror: Callable[[str, dict[str, object]], None],
    ) -> None:
        self._namespace = namespace
        self._handles = handles
        self._spawn = spawn
        self._send_invoked = send_invoked
        self._send_mirror = send_mirror
        self._calls = asyncio.Semaphore(32)
        self._tasks: dict[str, asyncio.Task[object]] = {}
        self._live: collections.OrderedDict[str, object] = collections.OrderedDict()
        self._pending: collections.OrderedDict[
            str, asyncio.Future[tuple[bool, object]]
        ] = collections.OrderedDict()

    def cancel(self, call_id: str) -> bool:
        task = self._tasks.get(call_id)
        if task is None:
            return False
        _ = task.cancel()
        return True

    def release(self, handle: str) -> None:
        self._live.pop(handle, None)

    def handles(self, show: Callable[[object], str]) -> list[dict[str, str]]:
        return [{"id": key, "repr": show(value)} for key, value in self._live.items()]

    def _retain(self, value: object) -> str:
        """Keep one live object addressable by the owner; identity-stable, oldest
        rolls out."""
        for key, held in self._live.items():
            if held is value:
                self._live.move_to_end(key)
                return key
        key = secrets.token_hex(16)
        self._live[key] = value
        self._live.move_to_end(key)
        while len(self._live) > LIVE_LIMIT:
            self._live.popitem(last=False)
        capture = getattr(value, "capture", None)
        if isinstance(capture, Capture):
            _ = self._spawn(self._mirror(key, value, capture))
        return key

    async def _mirror(self, key: str, obj: object, capture: Capture) -> None:
        """Stream one live reference's output tail, so the owner reads it without a
        round trip.

        Frames are coalesced to the mirror interval; the final frame carries the
        completion state, and the pump ends once the object has settled and quieted.
        """
        seen, quiet = -1, 0
        while self._live.get(key) is obj:
            await asyncio.sleep(MIRROR_INTERVAL)
            changed = capture.seen != seen
            if changed:
                seen, quiet = capture.seen, 0
            else:
                quiet += 1
            finished = getattr(obj, "exit_code", None)
            if changed or (finished is not None and quiet <= 1):
                self._send_mirror(key, _mirror_state(obj, capture))
            if finished is not None and quiet >= 3:
                return

    def _invoke_reply(
        self,
        call_id: str,
        result: object,
        state: dict[str, object] | None = None,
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
                "id": call_id,
                "ok": True,
                "handle": self._retain(result),
            }
            if state is not None:
                reply["state"] = state
            return reply
        if len(encoded) > MAX_RESULT_BYTES:
            return {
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
                "id": call_id,
                "ok": True,
                "handle": self._retain(result),
                "value": wire,
            }
        if state is not None:
            return {
                "id": call_id,
                "ok": True,
                "handle": self._retain(result),
                "state": state,
            }
        return {"id": call_id, "ok": True, "value": wire}

    def _resolve_owner_ref(self, ref: str) -> object:
        obj = self._live.get(ref)
        if obj is None:
            raise LookupError(f"live reference {ref!r} is gone")
        return obj

    async def _resolve_owner_pending(self, pending: str) -> object:
        future = self._pending.get(pending)
        if future is None:
            raise LookupError(f"pending call {pending!r} is gone")
        ok, resolved = await future
        if not ok:
            _raise_failed(resolved)
        return resolved

    async def _resolve_owner_encoded_dict(
        self, pairs: list[object]
    ) -> dict[object, object]:
        # A dict whose keys JSON cannot hold, or shaped like a marker.
        entries: list[tuple[object, object]] = []
        for pair in pairs:
            if not isinstance(pair, list) or len(pair) != 2:
                raise ValueError("invalid owner dict argument")
            entries.append((pair[0], pair[1]))
        return {
            await self._owner_args(key): await self._owner_args(item)
            for key, item in entries
        }

    async def _owner_dict_arg(self, value: dict[object, object]) -> object:
        if set(value) == {"__ref__"} and isinstance(ref := value.get("__ref__"), str):
            return self._resolve_owner_ref(ref)
        if set(value) == {"pending"} and isinstance(
            pending := value.get("pending"), str
        ):
            return await self._resolve_owner_pending(pending)
        if set(value) == {"__bytes__"} and isinstance(value.get("__bytes__"), str):
            return decode(value)
        if set(value) == {"__dict__"} and isinstance(pairs := value["__dict__"], list):
            return await self._resolve_owner_encoded_dict(pairs)
        return {key: await self._owner_args(item) for key, item in value.items()}

    async def _owner_args(self, value: object) -> object:
        """Resolve owner argument markers back to what the call expects.

        `{"__ref__": id}` names a live reference and `{"pending": id}` a call whose
        result this argument uses, resolved in order like a pending target, so an
        argument raced ahead of its own reply still lands. `{"__bytes__": b64}` is
        byte data, the same marker a reply value uses, decoded by albedo_values.
        """
        if isinstance(value, dict):
            return await self._owner_dict_arg(value)
        if isinstance(value, list):
            return [await self._owner_args(item) for item in value]
        return value

    def _resolve(self, name: str) -> object:
        """The callable a namespace-path invoke addresses; handles resolve first."""
        parts = name.split(".") if name else []
        if not all(part.isidentifier() and not part.startswith("_") for part in parts):
            raise ValueError(f"unaddressable owner invoke: {name!r}")
        obj = self._namespace.get(parts[0]) if parts else None
        if obj is None:
            raise LookupError(
                "no remote binding "
                + repr(parts[0] if parts else name)
                + "; rem.tools() lists what exists"
            )
        for part in parts[1:]:
            obj = getattr(obj, part)
        return obj

    async def _target_object(self, target: object) -> object | None:
        """The object a target names: a live reference, pending result, or nothing.

        A `{"pending": id}` target waits for the call that produced the object, so
        method calls raced ahead of their own reply still resolve in order.
        """
        if not isinstance(target, dict):
            return None
        key = target.get("handle")
        if isinstance(key, str):
            return self._resolve_owner_ref(key)
        pending = target.get("pending")
        if isinstance(pending, str):
            return await self._resolve_owner_pending(pending)
        return None

    def _mirror_base(self, base: object) -> None:
        """A call such as text() can see its job end, and the owner reads
        exit_code from the mirror, so the job's state goes ahead of the reply."""
        capture = getattr(base, "capture", None)
        if isinstance(capture, Capture):
            key = next((key for key, held in self._live.items() if held is base), None)
            if key is not None:
                self._send_mirror(key, _mirror_state(base, capture))

    async def _resolve_chained(
        self, call_id: str, *, ok: bool, value: object, base: object
    ) -> tuple[object, dict[str, object]]:
        if not ok:
            _raise_failed(value)
        result = value
        if inspect.isawaitable(result) and not isinstance(result, tuple(self._handles)):
            result = await result
        self._mirror_base(base)
        capture = getattr(result, "capture", None)
        state = _mirror_state(result, capture) if isinstance(capture, Capture) else None
        return result, self._invoke_reply(call_id, result, state)

    async def _finish_chained(
        self, call_id: str, *, ok: bool, value: object, base: object
    ) -> None:
        """Settle and answer one chained call, the way serve answers its own."""
        future = self._pending.get(call_id)
        failure: BaseException | None = None
        result: object = None
        try:
            result, reply = await self._resolve_chained(
                call_id, ok=ok, value=value, base=base
            )
        except BaseException as error:  # noqa: BLE001 -- settle pending future and return error reply for chained call
            failure = error
            reply = _failed_reply(call_id, error)
        finally:
            if future is not None and not future.done():
                future.set_result(
                    (failure is None, failure if failure is not None else result)
                )
        self._send_invoked(reply)

    async def _resolve_chain_entries(
        self, message: albedo_api.Invoke
    ) -> list[tuple[str, str, str, list[object], dict[str, object]]]:
        chain: list[tuple[str, str, str, list[object], dict[str, object]]] = []
        for entry in message.get("then", []):
            chain.append(
                (
                    entry["id"],
                    entry["target"]["pending"],
                    entry["name"],
                    [await self._owner_args(item) for item in entry.get("args", ())],
                    {
                        key: await self._owner_args(item)
                        for key, item in entry.get("kwargs", {}).items()
                    },
                )
            )
        return chain

    async def _execute_owner_invoke(
        self,
        call_id: str,
        message: albedo_api.Invoke,
    ) -> tuple[
        object,
        dict[str, object] | None,
        list[tuple[str, bool, object, object]] | None,
    ]:
        async with self._calls:
            base = await self._target_object(message.get("target"))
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
                call = self._resolve(name) if base is None else _method(base, name)
                args = [
                    await self._owner_args(item) for item in message.get("args", [])
                ]
                kwargs = {
                    key: await self._owner_args(item)
                    for key, item in message.get("kwargs", {}).items()
                }
                # Chained arguments resolve first: once the call is made, its
                # chain must follow with nothing awaited in between.
                chain = await self._resolve_chain_entries(message)
                if not callable(call):
                    raise TypeError(f"owner invoke {name!r} is not callable")
                result = call(*args, **kwargs)
                if inspect.isawaitable(result) and not isinstance(
                    result, tuple(self._handles)
                ):
                    result = await result
                self._mirror_base(base)
                chained = _make_chain(call_id, (True, result), chain)
            capture = getattr(result, "capture", None)
            state = (
                _mirror_state(result, capture) if isinstance(capture, Capture) else None
            )
            return result, state, chained

    async def serve(self, message: albedo_api.Invoke) -> None:
        """One owner tool call: resolve, call, await by the cell rule, reply once.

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
        loop = asyncio.get_running_loop()
        self._tasks[call_id] = task
        future: asyncio.Future[tuple[bool, object]] = loop.create_future()
        self._pending[call_id] = future
        self._pending.move_to_end(call_id)
        entries = message.get("then", [])
        for entry in entries:
            self._pending[entry["id"]] = loop.create_future()
        while len(self._pending) > LIVE_LIMIT:
            self._pending.popitem(last=False)
        chained: list[tuple[str, bool, object, object]] | None = None
        reply: dict[str, object]
        result: object = None
        state: dict[str, object] | None = None
        failure: BaseException | None = None
        try:
            result, state, chained = await self._execute_owner_invoke(call_id, message)
        except BaseException as error:  # noqa: BLE001 -- translate any owner-invoke failure into an error reply
            failure = error
            reply = _failed_reply(call_id, error)
        else:
            reply = self._invoke_reply(call_id, result, state)
        finally:
            self._tasks.pop(call_id, None)
            if not future.done():
                future.set_result(
                    (failure is None, failure if failure is not None else result)
                )
        self._send_invoked(reply)
        if chained is None:
            # The call failed before its chain was made: each chained call fails
            # with it, since what it was to be made on never existed.
            chained = [(entry["id"], False, failure, None) for entry in entries]
        for chained_id, ok, value, base in chained:
            _ = self._spawn(
                self._finish_chained(chained_id, ok=ok, value=value, base=base)
            )
