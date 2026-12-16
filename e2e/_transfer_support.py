"""Moving sessions between two daemons: the loopback ssh a source daemon
reaches its target through, and the transfer and move routes the scenarios
drive.

A move's source reaches the target over ssh. `loopback_ssh` puts an ssh on
the source daemon's PATH that runs each command on this machine, with
ALBEDO_HOME set to the home the `hosts` directory names for the target host,
so the relay the move stages there calls that daemon. The host's login shell
reads no profile, so the PATH the ssh sets is the host's.

The move helpers ask the source daemon to drive a move; the daemon-to-daemon
transfer routes are its driver's alone.
"""

import contextlib
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from harness import ROOT

# An ssh whose every connection fails, as an unreachable host's does, while
# the `down` switch exists.
DOWN_SSH = """#!/bin/sh
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
target=$1
shift
[ -n "$query" ] && exit 0
if [ -e {down} ]; then
  echo "ssh: connect to host $target port 22: Network is unreachable" >&2
  exit 255
fi
exec env -i HOME={home} ALBEDO_HOME="$(cat {hosts}/"$target")" \
PATH={path} SHELL={login} /bin/sh -c "$*"
"""

# The host's login shell. It sources no profile: /etc/profile may replace PATH
# (NixOS's does), dropping the fake host's python3 for the system's or none.
LOGIN_SHELL = """#!/bin/sh
[ "$1" = -l ] && shift
exec /bin/sh "$@"
"""

MOVE_SETTLED = ("checklist", "active", "failed")


def executable(path: Path, content: str) -> Path:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)
    return path


def remote_bin(directory: Path) -> Path:
    """The fake host's bin directory: python3 and nothing else of its own."""
    directory.mkdir(exist_ok=True)
    Path(directory / "python3").symlink_to(shutil.which("python3") or sys.executable)
    return directory


def login_shell(local: Path) -> Path:
    """Writes the host's login shell into `local` and answers its path."""
    return executable(local / "loginsh", LOGIN_SHELL)


@dataclass
class Loopback:
    """Where a `loopback_ssh` keeps its hosts: each file in `hosts` names a
    host and holds the ALBEDO_HOME its commands run with; `remote_home` is
    the host's HOME, and while `down` exists the host is out of reach."""

    remote_home: Path
    hosts: Path
    down: Path


def loopback_ssh(app: Any, root: Path) -> Loopback:
    """Puts the `DOWN_SSH` loopback ssh ahead of the daemon's PATH, from an
    Albedo fixture's prepare. `root` holds the hosts and the down switch;
    the ssh, its login shell and the hosts' HOME stay under the daemon's
    root and go with it."""
    loopback = Loopback(app.root / "remote-home", root / "hosts", root / "down")
    loopback.hosts.mkdir()
    local = app.root / "local-bin"
    for directory in (loopback.remote_home, local):
        directory.mkdir(exist_ok=True)
    remote = remote_bin(root / "remote-bin")
    path = app.daemon.env["PATH"]
    executable(
        local / "ssh",
        DOWN_SSH.format(
            down=loopback.down,
            hosts=loopback.hosts,
            home=loopback.remote_home,
            path=shlex.quote(f"{remote}{os.pathsep}{path}"),
            login=login_shell(local),
        ),
    )
    app.daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
    app.daemon.env["PATH"] = f"{local}{os.pathsep}{path}"
    return loopback


def drop_relays(remote_home: str | os.PathLike[str]) -> None:
    """Ends the transfer relays running on this loopback host, the ones whose
    command line holds `remote_home`, as a dropped connection would. Relays
    of other tests and other gates on the machine keep running: a pattern
    that matched every relay would end their moves mid-call."""
    listing = subprocess.run(
        ["ps", "-ww", "-eo", "pid=,args="],  # noqa: S607
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    home = f"{str(Path(remote_home)).rstrip(os.sep)}{os.sep}"
    for line in listing.splitlines():
        pid, _, args = line.strip().partition(" ")
        if "albedo_transfer_relay" in args and home in args:
            with contextlib.suppress(ProcessLookupError):
                os.kill(int(pid), signal.SIGTERM)


def wait_for(
    predicate: Callable[[], Any],
    timeout: float = 60,
    message: str | Callable[[], str] = "condition not met",
    every: float = 0.1,
) -> Any:
    """The predicate's first true answer. `message` may be a function, read
    when the wait gives up."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(every)  # noqa: AL030 -- wait_for polling interval
    raise AssertionError(message() if callable(message) else message)


# ---- requests ---------------------------------------------------------------


class Refused(Exception):
    """A daemon's problem answer: status and decoded body."""

    def __init__(self, code: int, body: Any) -> None:
        super().__init__(f"{code}: {body}")
        self.code = code
        self.body = body


def request(
    daemon: Any,
    method: str,
    path: str,
    data: bytes | None = None,
    content_type: str = "application/json",
    headers: dict[str, str] | None = None,
) -> bytes:
    """A raw request, for bodies and answers that are not JSON objects, such
    as a transfer segment. A problem answer raises `Refused`."""
    sent = {"Authorization": f"Bearer {daemon.connection['token']}", **(headers or {})}
    if data is not None:
        sent["Content-Type"] = content_type
    req = urllib.request.Request(  # noqa: S310
        daemon.base + path, data=data, method=method, headers=sent
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as response:  # noqa: S310
            return response.read()
    except urllib.error.HTTPError as failure:
        raise Refused(failure.code, json.loads(failure.read())) from None


def answer(
    daemon: Any,
    method: str,
    path: str,
    body: Any = None,
    headers: dict[str, str] | None = None,
) -> Any:
    """A JSON request and its decoded answer."""
    data = None if body is None else json.dumps(body).encode()
    return json.loads(request(daemon, method, path, data, headers=headers))


def idle(
    daemon: Any,
    session: str,
    timeout: float = 60,
    message: str | Callable[[], str] | None = None,
) -> Any:
    """The session's snapshot once it is idle with nothing pending. A daemon
    still opening the session answers 503, which is waited out."""

    def settled() -> Any:
        try:
            snapshot = answer(daemon, "GET", f"/sessions/{session}?tail=0")
        except Refused as refused:
            if refused.code != 503:
                raise
            return None
        if snapshot["status"]["phase"] == "idle" and not snapshot["pending_inputs"]:
            return snapshot
        return None

    return wait_for(settled, timeout, message or f"session {session} did not settle")


# ---- a move the source drives -----------------------------------------------


def preflight(source: Any, session: str, target: str) -> Any:
    """What the source says of moving `session` to `target`. A preflight
    answers within seconds, so one that finds the host's first probe still
    running says "still connecting"; this asks again, as a client does."""
    query = urllib.parse.urlencode({"session_id": session, "target": target})

    def ask() -> Any:
        with source.api("/transfers/preflight?" + query) as response:
            return json.load(response)

    def answered() -> Any:
        found = ask()
        reason = found.get("reason") or ""
        return not reason.startswith("still connecting to ") and found

    return wait_for(answered, 60, lambda: f"the target's probe never finished: {ask()}")


def start_move(
    source: Any, session: str, transfer: str, target: str, profiles: Any = None
) -> Any:
    """Asks the source to move `session` to `target`; the move it answers."""
    body: dict[str, Any] = {"transfer_id": transfer, "target": target}
    if profiles is not None:
        body["profiles"] = profiles
    with source.api(f"/sessions/{session}/move", body) as response:
        if response.status != 202:
            raise AssertionError(f"the move answered {response.status}, not 202")
        return json.load(response)


def read_move(source: Any, transfer: str) -> Any:
    with source.api(f"/transfers/{transfer}") as response:
        return json.load(response)


def settled_move(source: Any, transfer: str, timeout: float = 90) -> Any:
    """The move once it reaches its checklist, goes active or fails."""
    return wait_for(
        lambda: (move := read_move(source, transfer))["state"] in MOVE_SETTLED and move,
        timeout,
        lambda: f"the move never settled: {read_move(source, transfer)}",
    )


def finish_move(source: Any, transfer: str) -> Any:
    with source.api(f"/transfers/{transfer}/finish", {}) as response:
        if response.status != 200:
            raise AssertionError(f"finish answered {response.status}, not 200")
        return json.load(response)
