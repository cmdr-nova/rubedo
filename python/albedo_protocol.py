"""Checked JSON messages at the kernel and remote connection boundaries.

The `TypedDict` classes below are the wire contract: producers and consumers
keep using plain dictionaries. `parse_incoming` and `parse_remote` validate an
untrusted dictionary against that contract before it reaches the event loop,
using a Pydantic discriminated union (on `type`) in strict mode, so a JSON
number never stands in for a boolean, a boolean never stands in for an
integer, and numeric strings are never coerced. Unknown fields are kept:
several frames carry fields their `TypedDict` only partly describes (a `done`
frame's result, a job view's rows), and dropping them would change the wire.

Validation is built lazily on first use. Importing this module, as every
kernel bootstrap does, therefore does not pay for Pydantic's import or schema
build; a long-lived kernel pays that once, on its first frame. Importing it
requires no third-party package, so a bootstrap can import it before the
managed environment exists. Validation errors hide their input values: a
frame can carry cell source or a token, and neither may appear in an error
string.
"""

import threading
from collections.abc import Callable
from typing import Annotated, Literal, cast

try:
    # Pydantic rejects `typing.TypedDict` before Python 3.12, and the managed
    # environment always carries this as a Pydantic dependency.
    from typing_extensions import NotRequired, TypedDict
except ImportError:  # a bare host interpreter, before any environment exists
    from typing import NotRequired, TypedDict


class Execute(TypedDict):
    type: Literal["execute"]
    id: str
    code: str
    durable: NotRequired[bool]
    snapshots: NotRequired[bool]
    max_edge: NotRequired[int]
    text_only: NotRequired[bool]
    timeout_ms: NotRequired[int]


class HostSuccess(TypedDict):
    ok: Literal[True]
    value: object


class HostFailure(TypedDict):
    ok: Literal[False]
    code: str
    message: str


HostReply = HostSuccess | HostFailure


class Reply(TypedDict):
    type: Literal["reply"]
    id: str
    value: HostReply


class Interrupt(TypedDict):
    type: Literal["interrupt"]
    id: str
    # `memory` is the kernel's own, from its memory guard; the owner sends the others.
    reason: NotRequired[Literal["deadline", "cancelled", "memory"]]


class Shutdown(TypedDict):
    type: Literal["shutdown"]


Invoke = TypedDict(
    "Invoke",
    {
        "type": Literal["invoke"],
        "id": str,
        "name": NotRequired[str],
        "target": NotRequired[dict[str, str]],
        "args": NotRequired[list[object]],
        "kwargs": NotRequired[dict[str, object]],
        "await": NotRequired[bool],
    },
)


class Introspect(TypedDict):
    type: Literal["introspect"]
    id: str


class Release(TypedDict):
    type: Literal["release"]
    handle: str


class State(TypedDict):
    """Save the namespace to disk, or revive it from an earlier save."""

    type: Literal["snapshot", "restore"]
    id: str
    path: str
    originals: NotRequired[str]


class JobStop(TypedDict):
    """Stop a background job."""

    type: Literal["job_stop"]
    id: str


class JobList(TypedDict):
    """Ask for every job the kernel knows, finished ones included."""

    type: Literal["job_list"]
    id: str


class JobRead(TypedDict):
    """Read one page of a job's output; without `offset`, the page that ends it."""

    type: Literal["job_read"]
    id: str
    job: str
    offset: NotRequired[int]
    limit: int


class CellClaim(TypedDict):
    """Ask for a cell's result after a restart; a running one is backgrounded."""

    type: Literal["cell_claim"]
    id: str
    cell: str


Incoming = (
    Execute
    | Reply
    | Interrupt
    | Shutdown
    | Invoke
    | Introspect
    | Release
    | State
    | JobStop
    | JobList
    | JobRead
    | CellClaim
)


class SavedCell(TypedDict):
    id: str
    source: str
    started: bool
    parent: str | None
    finished: bool


class Ready(TypedDict):
    type: Literal["ready"]
    pid: int
    pgid: int | None
    leader: str | None


class StartupError(TypedDict):
    type: Literal["startup_error"]
    message: str


class RemoteCall(TypedDict):
    type: Literal["call"]
    id: str
    method: str
    args: dict[str, object]


class InvocationError(TypedDict):
    ename: str
    evalue: str
    traceback: list[str]


class MirrorState(TypedDict, total=False):
    job: str | None
    seen: int
    tail: str
    tail_bytes: int
    exit_code: int | None
    timed_out: bool
    duration: float | None


class Invoked(TypedDict):
    type: Literal["invoked"]
    id: str
    ok: bool
    value: NotRequired[object]
    handle: NotRequired[str]
    state: NotRequired[MirrorState]
    error: NotRequired[InvocationError]
    cancelled: NotRequired[bool]


class RemoteHandle(TypedDict):
    id: str
    repr: str


class Introspected(TypedDict):
    type: Literal["introspected"]
    id: str
    names: list[str]
    handles: list[RemoteHandle]


class Mirror(MirrorState):
    type: Literal["mirror"]
    handle: str


class RemoteEvent(TypedDict):
    type: Literal["job_start", "job", "trace", "done"]
    id: str
    service: NotRequired[bool]  # job_start: nothing waits on the job's end


class RemoteCleanup(TypedDict):
    type: Literal["cleanup"]
    module: str


class JobStopReply(TypedDict):
    type: Literal["job_stop"]
    id: str
    ok: bool
    error: NotRequired[str]
    code: NotRequired[str]


class JobViewReply(TypedDict):
    """The answer to a `job_list` or `job_read`: its fields, or `code` and `error`."""

    type: Literal["job_list", "job_read"]
    id: str
    ok: bool
    code: NotRequired[str]
    error: NotRequired[str]


class CellClaimReply(TypedDict):
    """The answer to a `cell_claim`: the cell's done frame, if it knows one."""

    type: Literal["cell_claim"]
    id: str
    ok: bool
    done: NotRequired[dict[str, object]]


RemoteMessage = (
    Ready
    | StartupError
    | RemoteCall
    | Invoked
    | Introspected
    | Mirror
    | RemoteEvent
    | RemoteCleanup
    | JobStopReply
    | JobViewReply
    | CellClaimReply
)


class _CellsObservation(TypedDict):
    """A kernel's cell-count observation: counted by its owner, never typed.

    It has no `RemoteMessage` fields, but a remote kernel publishes it to the
    same reader, so remote validation accepts and passes it through.
    """

    type: Literal["cells"]


# What `parse_remote` accepts: the typed replies plus the count observation.
_RemoteWire = RemoteMessage | _CellsObservation


_Validate = Callable[[object], dict[str, object]]

_adapters_lock = threading.Lock()
# `(incoming, remote, ValidationError)` validators once built; see `_adapters`.
_adapters_cache: tuple[_Validate, _Validate, type[Exception]] | None = None


def _adapters() -> tuple[_Validate, _Validate, type[Exception]]:
    """Build the strict discriminated adapters on first use, once.

    Pydantic and its schema build stay out of the import path of every kernel
    bootstrap (`albedo_kernel`, the spare, and the zygote all import this
    module through `albedo_cells`); the first frame a kernel receives pays
    for them, and every later frame reuses the compiled schemas.
    """
    global _adapters_cache
    cached = _adapters_cache
    if cached is not None:
        return cached
    with _adapters_lock:
        if _adapters_cache is not None:
            return _adapters_cache
        from pydantic import ConfigDict, Field, TypeAdapter, ValidationError

        strict = ConfigDict(strict=True, extra="allow", hide_input_in_errors=True)
        incoming = TypeAdapter(
            Annotated[Incoming, Field(discriminator="type")], config=strict
        )
        remote = TypeAdapter(
            Annotated[_RemoteWire, Field(discriminator="type")], config=strict
        )
        _adapters_cache = (
            cast(_Validate, incoming.validate_python),
            cast(_Validate, remote.validate_python),
            ValidationError,
        )
        return _adapters_cache


def _validated(
    validate: _Validate, error_type: type[Exception], value: object
) -> dict[str, object]:
    try:
        return validate(value)
    except error_type as error:
        # Callers at both boundaries already treat ValueError as a bad frame.
        raise ValueError(str(error)) from error


def parse_incoming(value: object) -> Incoming:
    """Validate a kernel request before it reaches the event loop."""
    incoming, _, validation_error = _adapters()
    message = _validated(incoming, validation_error, value)
    if message.get("type") == "reply":
        # `1` satisfies `Literal[True]` by equality (and is normalised to
        # `True` in the validated copy), so the nested reply's flag needs
        # the boolean check on the original value the union cannot express.
        reply = value.get("value") if isinstance(value, dict) else None
        if not isinstance(reply, dict) or not isinstance(reply.get("ok"), bool):
            raise ValueError("reply.value.ok: invalid field type")
    if message.get("type") == "invoke" and "target" in message:
        # A target names exactly one live handle or one pending call; the
        # dictionary shape alone cannot say that.
        target = message["target"]
        if not isinstance(target, dict) or set(target) not in ({"handle"}, {"pending"}):
            raise ValueError("invoke.target: expected exactly one handle or pending")
    return cast(Incoming, message)


def parse_remote(value: object) -> RemoteMessage:
    """Validate remote replies and the event fields the owner consumes."""
    _, remote, validation_error = _adapters()
    message = _validated(remote, validation_error, value)
    if message.get("type") == "invoked":
        # Two relationships the dictionary shape alone cannot say: a failed
        # call carries its error, and a successful one carries a value or a
        # handle for the value it kept.
        if ("error" in message or not message.get("ok")) and not isinstance(
            message.get("error"), dict
        ):
            raise ValueError("invoked.error: expected an object")
        if message.get("ok") and "handle" not in message and "value" not in message:
            raise ValueError("invoked.value: required without handle")
    return cast(RemoteMessage, message)
