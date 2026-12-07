"""Shared fixtures for offline end-to-end tests, run through ``run.py``.

A provider is a scripted model (``fake_provider.py``, re-exported here): its
callback receives each decoded request and returns ``text(...)``,
``python(...)``, ``error(...)``, or a custom ``Reply``. Streaming wire
formats are served, picked by the request path: Chat Completions, OpenAI
Responses, Anthropic Messages and Gemini ``generateContent``. Shared protocol
tests do not establish provider authentication or service behaviour.
``Provider(catalog=...)`` also serves a local models catalog. ``Albedo`` gives each
fixture a separate workspace and provider route on one shared HTTP server, on the daemon
the runner gave its test. Tests share one daemon and keep to their own profile; an
``@exclusive`` test, which may change global settings or restart the daemon, gets a
fresh one that boots after its fixture's ``prepare(app)`` and is discarded afterwards,
so it never restores what it changed. An ``@exclusive_class`` class's tests take turns
on private daemons instead: the first test's prepare boots one, each later test's
prepare must leave its environment and settings as they are, and a test that restarts
it, changes its settings or fails hands the next one a fresh daemon.
``daemon_resource(name, make)`` gives the tests on one private daemon one fake server,
so its address in their settings stays the same.
``providers={}`` leaves it unconfigured.
``peer_daemon(name)`` boots a second daemon for the running test, on any lane:
its own home, from the same snapshot, discarded when the test ends.
Setting ``app.daemon.open_files = (soft, hard)`` in ``prepare`` boots that
daemon under an open-file limit. Boot and restart use ``albedo daemon`` to
validate readiness without listing or formatting every stored session; scenarios
that exercise session listing do so explicitly.
``app.delete_tree(session)`` deletes a session and its descendants and returns
the outcome. ``write_extensions(settings)`` replaces extensions.json without
letting the daemon reach the network, and ``store_secrets(section, value)`` writes a
creds.json section such as the OAuth ``accounts`` or ``mcp`` server secrets.
A response ``Reply(..., usage=None)`` omits provider usage.
A ``python(...)`` cell that starts with ``LOOPBACK_REMOTE`` has ``rem`` bound to
a remote connection whose ssh runs everything on this machine.

Example::

    from harness import Albedo, Provider, text

    provider = Provider(lambda request: text("hello"))
    try:
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "say hello").close()
            app.idle(session)
            assert provider.requests
    finally:
        provider.close()
"""

import atexit
import contextlib
import errno
import http.client
import io
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import uuid
from collections.abc import Callable, Generator, Iterable, Iterator
from pathlib import Path
from typing import Any, Never, Self, cast

import fake_provider
from fake_provider import Reply, error, python, quota_error, text  # noqa: F401

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test"))
import scratch  # noqa: E402

scratch.claim("e2e")
# A test daemon needs two schedulers, and busy-waiting ones make every boot
# pin all cores of the machine.
TEST_VM_FLAGS = "+S 2:2 +SDcpu 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"
# The standbys this run's CLIs start (robot-docs/runtime.md, "standby") live
# here, never shared with another run, and shutdown() stops them. Short, for
# the socket path limit.
STANDBY_DIR = Path(tempfile.mkdtemp(prefix="albedo-standby-", dir="/tmp"))
# Named provider settings supplement credential suffixes used by the dynamic
# models catalog. Keep this policy in sync with Go's providerEnvironment.
PROVIDER_ENVIRONMENT = (
    "ALIBABA_BASE_URL",
    "COPILOT_GITHUB_WEB",
    "COPILOT_GITHUB_API",
    "MISTRAL_BASE_URL",
    "OPENCODE_CONSOLE_SERVER",
    "OPENCODE_GO_BASE_URL",
    "OPENCODE_ZEN_BASE_URL",
    "PERPLEXITY_BASE_URL",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_PROFILE",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_VERTEX_PROJECT",
    "GOOGLE_VERTEX_LOCATION",
)
# Extension settings that keep a daemon off the network: the models catalog
# never refreshes by itself and the model facts fetch no remote copy.
OFFLINE: dict[str, Any] = {"models": {"refreshHours": 0}, "modelFacts": {"url": None}}


def operation_id(timestamp: int | None = None) -> str:
    """Generate one UUIDv7 action identity, optionally at a fixture time."""
    milliseconds = int(time.time() * 1000) if timestamp is None else timestamp
    bits = (milliseconds << 80) | (7 << 76) | secrets.randbits(76)
    bits = (bits & ~(3 << 62)) | (2 << 62)
    return str(uuid.UUID(int=bits))


def exclusive[T](target: T) -> T:
    """Run the test, or every test of the class, on a daemon of its own that
    boots after the fixture's prepare step and is discarded afterwards: it may
    change global settings or restart the daemon."""
    setattr(target, "_e2e_exclusive", True)  # noqa: B010
    return target


def daemon_resource[T](name: str, make: Callable[[], T]) -> T:
    """The resource ``make()`` built for this test's private daemon, such as a
    fake server whose address a prepare step writes into its settings: the
    tests that take turns on one daemon share it, and it closes, if it can,
    with the daemon. A test resets what it records before relying on it."""
    daemon = current_daemon()
    assert not daemon.concurrent, "a shared daemon's tests each own their servers"
    with daemon.lock:
        if name not in daemon.resources:
            daemon.resources[name] = make()
        return daemon.resources[name]


def exclusive_class[T](target: T) -> T:
    """Run the class's tests one after another on private daemons they share:
    each test needs the daemon to itself (it reads the active provider or
    every session), but its prepare step sets what the first test's did. A
    test that restarts the daemon, changes a global settings file, or fails
    hands the next test a fresh daemon; one that is @exclusive gets its own."""
    setattr(target, "_e2e_class_daemon", True)  # noqa: B010
    return target


_daemons: list[Daemon] = []
# The launcher of this run's daemon build; see snapshot_daemon().
_executable: str | None = None
_daemons_lock = threading.RLock()
_current = threading.local()
daemon_boots = 0
boot_seconds = 0.0
restart_seconds = 0.0
# mist closes a keep-alive connection after 10 idle seconds; one idle for less
# than this is reused, so a request never races the daemon closing it.
KEEP_ALIVE_SECONDS = 5
# How long one daemon request may take to answer. A test daemon answers in
# milliseconds; a run that shares its machine with others may raise this.
REQUEST_SECONDS: int = 20


class Provider(fake_provider.Provider):
    """A scripted model the running test owns: the runner releases its route once the
    test's sessions stop."""

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        getattr(_current, "providers", []).append(self)


class _Connection(http.client.HTTPConnection):
    """A daemon connection that notes when it can carry the next request."""

    def __init__(self, port: int, token: str) -> None:
        super().__init__("127.0.0.1", port, timeout=REQUEST_SECONDS)
        self.token = token
        self.response_class = _Response
        self.used_at = time.monotonic()
        self.reusable = True
        self.response: _Response | None = None

    def idle(self) -> bool:
        """Whether the next request may go out on this connection: its last
        response is done with and the daemon has not dropped it yet."""
        return (
            self.sock is not None
            and self.reusable
            and (self.response is None or self.response.isclosed())
            and time.monotonic() - self.used_at < KEEP_ALIVE_SECONDS
        )


class _Response(http.client.HTTPResponse):
    """Closing drains a short unread body so the connection can be reused;
    an event stream or a long body gives the connection up instead."""

    connection: _Connection | None = None

    def close(self) -> None:
        if self.headers is None:
            # begin() died before any status line: there is no body to drain,
            # and reading headers here would mask the error that stopped it.
            super().close()
            return
        connection = self.connection
        streaming = (self.getheader("content-type", "") or "").startswith(
            "text/event-stream"
        )
        if connection is not None and streaming:
            connection.reusable = False
        if connection is not None and not self.isclosed():
            if streaming or self.length is None or self.length > 1 << 20:
                connection.reusable = False
            else:
                try:
                    self.read()
                except OSError, http.client.HTTPException:
                    connection.reusable = False
        super().close()
        if connection is not None:
            connection.used_at = time.monotonic()
            if self.will_close or not connection.reusable:
                connection.close()


def log_tail(path: Path, offset: int = 0) -> str:
    try:
        with path.open("rb") as log:
            log.seek(0, os.SEEK_END)
            log.seek(max(offset, log.tell() - 8000))
            return log.read(8000).decode(errors="replace")
    except FileNotFoundError:
        return ""


class Daemon:
    """One daemon and its hermetic home. A concurrent daemon is shared by
    tests that each keep to their own provider profile; any other serves one
    test, which may change its global state or restart it."""

    def __init__(
        self, name: str, *, concurrent: bool = False, serial: bool = False
    ) -> None:
        if not hasattr(sys.modules["__main__"], "__file__"):
            # A daemon lives until the process that booted it exits, which a
            # long-lived interpreter or agent kernel never does.
            raise RuntimeError(
                "run E2E tests through e2e/run.py, not an interactive interpreter"
            )
        self.concurrent = concurrent
        # A serial daemon serves one test at a time, a class's tests in turn.
        self.serial = serial
        # Whether a serial daemon must not serve another test.
        self.spent = False
        self._settings: dict[str, Any] | None = None
        # What daemon_resource built for this daemon's tests, by name.
        self.resources: dict[str, Any] = {}
        self.lock = threading.RLock()
        # Resolved, so a path the daemon reports through a symlink (macOS /tmp) matches.
        self.root = Path(tempfile.mkdtemp(prefix=f"{name}-")).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        (self.root / "user-home").mkdir()
        # Nothing of the developer's albedo setup reaches the daemon.
        self.env = dict(
            {
                key: value
                for key, value in os.environ.items()
                if key not in PROVIDER_ENVIRONMENT
                and not key.endswith(("_API_KEY", "_TOKEN"))
                and key not in ("HOME", "ERL_FLAGS")
                and not key.startswith("ALBEDO_")
            },
            HOME=str(self.root / "user-home"),
            ALBEDO_HOME=str(self.home),
            ALBEDO_ROOT=str(ROOT),
            ALBEDO_NO_BROWSER="1",
            ALBEDO_SYSTEMCTL=str(self.root / "no-systemctl"),
            ALBEDO_LAUNCHCTL=str(self.root / "no-launchctl"),
            ALBEDO_PARENT_PID=str(os.getpid()),
            ALBEDO_STANDBY_DIR=str(STANDBY_DIR),
            ERL_FLAGS=TEST_VM_FLAGS,
            # Test daemons do not need the package-upgrade safety preload; the
            # daemon preload test removes this opt-out before it boots.
            ALBEDO_PRELOAD="0",
            ALBEDO_IDLE_SECONDS="10",
            # Kernels outlive a stopped daemon only this long; one whose home
            # is removed leaves at once.
            ALBEDO_KERNEL_GRACE_SECONDS="30",
            # An OS-picked intake port, so test daemons never take 8088 from
            # the developer's daemon.
            ALBEDO_WEBHOOK_PORT="0",
            ALBEDO_MCP_SECRET="configured-secret",
            ALBEDO_MCP_CLOSED=str(self.root / "closed"),
            ALBEDO_MCP_AMBIENT="must-not-reach-the-server",
        )
        if _executable:
            self.env["ALBEDO_DAEMON"] = _executable
        if "ALBEDO_TEST_CLI" in os.environ:
            self.env["ALBEDO_TEST_CLI"] = os.environ["ALBEDO_TEST_CLI"]
        # The pairing helper test.sh builds; the daemon runs it to check relays.
        if "ALBEDO_IROH_BIN" in os.environ:
            self.env["ALBEDO_IROH_BIN"] = os.environ["ALBEDO_IROH_BIN"]
        # Opt-in: NAME=VALUE pairs, space separated, for every test daemon, so
        # the whole suite can run under a non-default daemon setting. A test's
        # own `prepare` still overrides them.
        for pair in os.environ.get("ALBEDO_E2E_DAEMON_ENV", "").split():
            name, _, value = pair.partition("=")
            self.env[name] = value
        # A (soft, hard) open-file limit the CLI, and so the daemon it boots,
        # starts under; None passes on the test process's own.
        self.open_files: tuple[int, int] | None = None
        # The environment before any fixture prepared it, and as it booted.
        self.pristine_env = dict(self.env)
        self.booted_env = dict(self.env)
        self.connection: Any = None
        self.base: Any = None
        self._pid: int | None = None
        self._local = threading.local()
        self.boot_action: Callable[[Daemon], Any] | None = None
        self._launchers: list[subprocess.Popen[bytes]] = []
        self._commands: list[subprocess.Popen[Any]] = []
        with _daemons_lock:
            _daemons.append(self)

    @property
    def booted(self) -> bool:
        return self._pid is not None

    def boot(self) -> None:
        """Start the daemon; the first fixture boots it after its prepare."""
        global boot_seconds
        extensions = self.home / "extensions.json"
        if not extensions.exists():
            extensions.write_text(json.dumps(OFFLINE))
        if self.boot_action is not None:
            self.boot_action(self)
        started = time.monotonic()
        self.cli("daemon")
        self._refresh()
        with _daemons_lock:
            boot_seconds += time.monotonic() - started
        self.booted_env = dict(self.env)
        self._settings = self.settings()

    def settings(self) -> dict[str, Any]:
        """The global settings a test may change, by file name. Left out are
        config.json, which every fixture writes for itself, and the model
        catalogs and model facts the daemon refreshes on its own."""
        settings: dict[str, Any] = {}
        for path in self.home.glob("*.json"):
            if path.name in ("config.json", "daemon.json", "model-facts-remote.json"):
                continue
            if path.name == "models.json" or path.name.endswith("-models.json"):
                continue
            try:
                settings[path.name] = json.loads(path.read_bytes())
            except OSError, ValueError:
                settings[path.name] = None
        return settings

    def family_revision(self, session_id: str) -> Any:
        """The family revision a workspace move or subtree deletion is
        conditional on. The configuration resource carries none; the session
        representation does."""
        with self.api(f"/sessions/{session_id}?tail=0") as response:
            return json.load(response)["family_revision"]

    def delete_tree(self, session: str) -> dict[str, Any] | None:
        """Delete a session and its descendants; the outcome, or None when the
        session is already gone."""
        try:
            with self.api(f"/sessions/{session}/configuration") as response:
                response.read()
                etag = response.headers["ETag"]
            family = self.family_revision(session)
            with self.api(
                f"/sessions/{session}?scope=subtree&family_revision={family}",
                method="DELETE",
                headers={"If-Match": etag},
            ) as response:
                return json.load(response)
        except urllib.error.HTTPError as refused:
            if refused.code in (404, 410):
                return None
            raise

    def reuse(self) -> None:
        """Let a serial daemon serve its next test: stop the finished test's
        sessions and commands, put back the environment it booted with, and
        give the daemon up when the test changed its settings or process."""
        for command in self._commands:
            if command.poll() is None:
                command.kill()
            command.wait()
        self._commands.clear()
        try:
            with self.api("/sessions?scope=all") as response:
                listing = json.load(response)
            for session in listing["items"]:
                outcome = self.delete_tree(session["id"])
                if outcome and outcome["state"] != "complete":
                    self.spent = True
            if listing.get("next"):
                self.spent = True
        except OSError, ValueError, http.client.HTTPException, urllib.error.URLError:
            self.spent = True
        # The CLI reads the environment too, so a test may change it; the
        # running daemon never saw that.
        self.env.clear()
        self.env.update(self.booted_env)
        settings = self.settings()
        if settings != self._settings:
            self.spent = True

    def start_launcher(self) -> subprocess.Popen[bytes]:
        """Run the real launcher directly, retaining its log and process owner."""
        with (self.home / "daemon.log").open("ab") as log:
            process = subprocess.Popen(
                [self.env["ALBEDO_DAEMON"]],
                cwd=ROOT,
                env=self.env,
                stdout=log,
                stderr=log,
            )
        self._launchers.append(process)
        # Direct launches are our children. Reap them as soon as they exit so
        # another CLI can observe that the old daemon is gone during upgrade.
        threading.Thread(target=process.wait, daemon=True).start()
        return process

    def await_ready(self, timeout: float = 20) -> None:
        """Adopt the published endpoint once its authenticated API answers."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                self._refresh()
                with self.api("/server") as response:
                    if json.load(response)["state"] == "ready":
                        return
            except OSError, ValueError, http.client.HTTPException:
                pass
            time.sleep(0.02)
        self._fail("launcher did not publish an authenticated endpoint")

    def start_cli(self, *args: str, **streams: Any) -> subprocess.Popen[Any]:
        """Start a CLI command whose input or cancellation the fixture controls."""
        process = subprocess.Popen(
            [self.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")), *args],
            cwd=ROOT,
            env=self.env,
            **streams,
        )
        self._commands.append(process)
        return process

    def _refresh(self) -> None:
        global daemon_boots
        self.connection = json.loads((self.home / "daemon.json").read_text())
        self.base = f"http://127.0.0.1:{self.connection['port']}"
        if self.connection["pid"] != self._pid:
            # A new PID is valid only after the old daemon has exited.
            if self._pid is not None and alive(self._pid):
                raise AssertionError(f"a second daemon started in {self.home}")
            self._pid = self.connection["pid"]
            with _daemons_lock:
                daemon_boots += 1

    def restart(
        self, *, crash: bool = False, prepare: Callable[[], Any] | None = None
    ) -> None:
        """Replace the daemon under the same home, preparing storage between."""
        global restart_seconds
        started = time.monotonic()
        if crash:
            assert self._pid is not None
            os.kill(self._pid, signal.SIGKILL)
            # SIGKILL is asynchronous: a CLI started before the process is gone
            # reads the dead daemon's record and finds nothing listening.
            if not self._gone(timeout=15):
                self._fail("daemon did not die")
        elif not self._stop(timeout=15):
            self._fail("daemon did not stop")
        if prepare is not None:
            prepare()
        self.cli("daemon")
        self._refresh()
        # A daemon that restarted is no longer the one the class prepared.
        self.spent = True
        with _daemons_lock:
            restart_seconds += time.monotonic() - started

    def _stop(self, timeout: float) -> bool:
        try:
            with self.api("/server") as response:
                instance_id = json.load(response)["instance_id"]
            self.api(
                "/server/shutdown",
                {
                    "instance_id": instance_id,
                    "timeout_ms": min(timeout * 1000, 30000),
                },
            ).close()
        except OSError, http.client.HTTPException:
            pass
        return self._gone(timeout)

    def _gone(self, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        while self._pid is not None and alive(self._pid):
            if time.monotonic() > deadline:
                return False
            time.sleep(0.05)
        return True

    def shutdown(self) -> None:
        """Stop the daemon, killing it if it will not stop, and drop the home."""
        with self.lock:
            # A failed CLI boot may already have launched this private home's daemon.
            path = self.home / "daemon.json"
            if path.exists():
                self.connection = json.loads(path.read_text())
                self.base = f"http://127.0.0.1:{self.connection['port']}"
                self._pid = self.connection["pid"]
            if self._pid is not None:
                if alive(self._pid) and not self._stop(timeout=10):
                    with contextlib.suppress(ProcessLookupError):
                        os.kill(self._pid, signal.SIGKILL)
                self._pid = None
            for launcher in self._launchers:
                if launcher.poll() is None:
                    launcher.kill()
                launcher.wait()
            for command in self._commands:
                if command.poll() is None:
                    command.kill()
                command.wait()
            for resource in self.resources.values():
                if hasattr(resource, "close"):
                    resource.close()
            self.resources.clear()
            shutil.rmtree(self.root, ignore_errors=True)
        with _daemons_lock:
            if self in _daemons:
                _daemons.remove(self)

    def kill(self) -> None:
        """SIGKILL the daemon without waiting for its lock, even mid-stop."""
        pid = self._pid
        if pid is not None:
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)

    def discard(self) -> None:
        """Discard a finished test's daemon before its worker admits another."""
        self.kill()
        self.shutdown()

    def _fail(self, message: str) -> Never:
        tail = log_tail(self.home / "daemon.log")
        raise AssertionError(message + ("\n" + tail if tail else ""))

    def _connection(self) -> _Connection:
        connection = getattr(self._local, "connection", None)
        assert self.connection is not None
        port, token = self.connection["port"], self.connection["token"]
        # A restarted daemon has a new token and may be back on the same port.
        if connection is None or connection.token != token or not connection.idle():
            if connection is not None:
                # A response still being read, such as an event stream, keeps
                # its socket; closing it gives the connection up.
                connection.reusable = False
                if connection.response is None or connection.response.isclosed():
                    connection.close()
            connection = self._local.connection = _Connection(port, token)
        return connection

    def api(
        self,
        path: str,
        body: Any = None,
        *,
        method: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> http.client.HTTPResponse:
        """One daemon request over this thread's kept-alive connection. A
        socket per request, polled at test speed, leaves thousands of ports in
        TIME_WAIT; the host runs out and unrelated connections fail."""
        connection = self._connection()
        assert self.connection is not None
        connection.used_at = time.monotonic()
        payload = (
            None
            if body is None
            else body
            if isinstance(body, bytes)
            else json.dumps(body).encode()
        )
        try:
            connection.request(
                method or ("GET" if payload is None else "POST"),
                path,
                payload,
                {
                    "Authorization": "Bearer " + self.connection["token"],
                    "Content-Type": "application/merge-patch+json"
                    if method == "PATCH"
                    else "application/json",
                    **(headers or {}),
                },
            )
            response = cast("_Response", connection.getresponse())
        except BaseException:
            connection.close()
            raise
        response.connection, connection.response = connection, response
        if response.status < 400:
            return response
        payload = response.read()
        response.close()
        detail = payload.decode(errors="replace")
        if b"daemon_unavailable" in payload:
            # The daemon logs which call it gave up on.
            detail += "\n" + log_tail(self.home / "daemon.log")
        raise urllib.error.HTTPError(
            self.base + path,
            response.status,
            f"{response.reason} ({method} {path}): " + detail,
            response.headers,
            io.BytesIO(payload),
        )

    def cli(self, *args: str) -> str:
        command = [self.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")), *args]
        if self.open_files:
            command = [
                sys.executable,
                "-c",
                _WITH_OPEN_FILES,
                *map(str, self.open_files),
                *command,
            ]
        result = subprocess.run(
            command,
            cwd=ROOT,
            env=self.env,
            text=True,
            capture_output=True,
            timeout=45,
        )
        if result.returncode:
            self._fail(result.stdout + result.stderr)
        return result.stdout

    def install_shared_features(self) -> None:
        """Enable the additive global gateways concurrent tests rely on, once,
        before they start: none of them may change global state itself."""
        settings = json.loads((self.home / "extensions.json").read_text())
        settings.setdefault("enabled", {})["proxy"] = True
        (self.home / "extensions.json").write_text(json.dumps(settings))
        with self.api("/settings/extensions") as response:
            validator = response.getheader("ETag")
            response.read()
        self.api(
            "/settings/extensions",
            {"defaults": {"webhooks": True}},
            method="PATCH",
            headers={"If-Match": validator},
        ).close()


# Runs a command under a (soft, hard) open-file limit, as a shell started with
# that `ulimit -n` would.
_WITH_OPEN_FILES = """import os, resource, sys
resource.setrlimit(resource.RLIMIT_NOFILE, (int(sys.argv[1]), int(sys.argv[2])))
os.execv(sys.argv[3], sys.argv[3:])"""


def system_prompt(request: dict[str, Any]) -> str:
    """The system prompt a recorded provider request carries: the developer
    message that opens a Responses input, or the system message that opens
    Chat Completions messages. Empty when the request has none."""
    items = request.get("input", request.get("messages", []))
    first = items[0] if items else {}
    if isinstance(first, dict) and first.get("role") in ("developer", "system"):
        content = first.get("content", "")
        return content if isinstance(content, str) else ""
    return ""


def conversation(request: dict[str, Any]) -> list[dict[str, Any]]:
    """A recorded provider request's conversation items, after the system
    prompt that opens them."""
    items = request.get("input", request.get("messages", []))
    return items[1:] if system_prompt(request) else items


def latest_user(request: dict[str, Any]) -> Any:
    """Return the last user's content without its leading UTC timestamp."""
    messages = request.get("messages", request.get("input", []))
    return next(
        (
            strip_timestamp(item.get("content", ""))
            for item in reversed(messages)
            if item.get("role") == "user"
        ),
        "",
    )


def mcp_operations(request: dict[str, Any]) -> list[str]:
    """The `server/operation` names a request's MCP context lists, read the
    way the model reads it: an extension's latest `<extension-context>` block
    stands (a capability note supersedes the pinned one) unless a note says
    its context was removed. Every MCP server, configured or an editor's, is
    reached from Python, never as a model tool."""

    def strings(value: Any) -> Iterator[str]:
        if isinstance(value, str):
            yield value
        elif isinstance(value, (dict, list)):
            for item in value.values() if isinstance(value, dict) else value:
                yield from strings(item)

    found = re.compile(
        r'<extension-context name="([^"]+)">(.*?)</extension-context>'
        r"|Context removed: ([^.\s]+)\.",
        re.S,
    )
    blocks: dict[str, dict[str, list[str]]] = {}
    texts = [system_prompt(request)]
    texts += strings(request.get("input", request.get("messages", [])))
    for value in texts:
        for match in found.finditer(value):
            if match.group(3):
                blocks.pop(match.group(3), None)
                continue
            servers: dict[str, list[str]] = {}
            for line in match.group(2).split("\n"):
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if (
                    isinstance(entry, dict)
                    and "server" in entry
                    and "operations" in entry
                ):
                    servers[entry["server"]] = entry["operations"]
            blocks[match.group(1)] = servers
    return sorted(
        f"{server}/{name}"
        for servers in blocks.values()
        for server, names in servers.items()
        for name in names
    )


def mcp_call(operation: str, **arguments: Any) -> Reply:
    """A cell that calls one MCP operation and prints its result as JSON, the
    way a model reaches any MCP server."""
    return python(
        f"r = await mcp.call({operation!r}, {arguments!r})\nprint(json.dumps(r))"
    )


def cell_result(raw: str) -> dict[str, Any]:
    """A python call's result as the model reads it: the JSON line, with
    `output` set to the printed text after it. A call that could not run is
    one JSON object."""
    head, _, output = raw.partition("\n")
    result = json.loads(head)
    result.setdefault("output", output)
    return result


def cell_output(raw: str) -> str:
    """What a python call's output printed."""
    return cell_result(raw)["output"]


_TIMESTAMP_LINE = re.compile(r"^\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\]\n")


def strip_timestamp(text: Any) -> Any:
    return _TIMESTAMP_LINE.sub("", text, count=1) if isinstance(text, str) else text


# The daemon tells the model things in `<system-note>` tags, some with an
# origin attribute, and kernel notices in `<system-notice>`; it emits both.
_NOTE_OPEN = re.compile(r"<system-(?:note|notice)[ >]")


def has_note(text: str) -> bool:
    """Whether text holds a daemon note or notice anywhere."""
    return _NOTE_OPEN.search(text) is not None


def before_note(text: str) -> str:
    """text up to its first daemon note or notice, which rides after it."""
    return _NOTE_OPEN.split(text, maxsplit=1)[0]


def notes_in(text: str) -> list[str]:
    """Each daemon note or notice in text, from its tag to the first close."""
    return re.findall(
        r"<system-(?:note|notice)[ >].*?</system-(?:note|notice)>", text, re.DOTALL
    )


def prompt_text(request: dict[str, Any]) -> str:
    """The last user's text without its leading UTC timestamp or a trailing
    daemon note or notice: one (a restore after a kernel release, a switch)
    rides on the user turn, and a scripted provider keyed on the prompt must
    still match it. A note sent on its own, after a cell's result, is not the
    prompt."""
    messages = request.get("messages", request.get("input", []))
    return next(
        (
            before_note(strip_timestamp(str(item.get("content", ""))))
            for item in reversed(messages)
            if item.get("role") == "user" and not is_note(item)
        ),
        "",
    )


def fresh_prompt(request: dict[str, Any]) -> str:
    """prompt_text while the model has not answered it yet: only daemon notes
    follow the prompt. Empty after a cell's result or the model's reply, so a
    scripted reply keyed on the prompt runs once, even when a note sent on its
    own wakes a later turn."""
    messages = request.get("messages", request.get("input", []))
    for item in reversed(messages):
        if not is_note(item):
            return prompt_text(request) if item.get("role") == "user" else ""
    return ""


def is_note(item: dict[str, Any]) -> bool:
    """Whether a request item is a daemon note or notice sent on its own."""
    return (
        item.get("role") == "user"
        and _NOTE_OPEN.match(strip_timestamp(str(item.get("content", "")))) is not None
    )


def turn_notes(request: dict[str, Any]) -> list[str]:
    """The daemon notes of the last prompt's turn: those queued ahead of the
    prompt that the turn opened with, those riding on it, and those sent after
    a cell's result, such as the one a kernel's arrival leaves."""
    messages = request.get("messages", request.get("input", []))
    prompts = [
        i
        for i, item in enumerate(messages)
        if item.get("role") == "user" and not is_note(item)
    ]
    start = prompts[-1] if prompts else 0
    while start > 0 and is_note(messages[start - 1]):
        start -= 1
    return [
        part
        for item in messages[start:]
        if item.get("role") == "user"
        for part in notes_in(str(item.get("content", "")))
    ]


def wait_until(condition: Callable[[], Any], seconds: float, message: str) -> Any:
    """Return the condition's first truthy value, polled until `seconds` pass."""
    # Checked after every sleep: a waiter that runs again only past its
    # deadline still sees a condition met while it waited.
    deadline = time.monotonic() + seconds
    while not (value := condition()):
        if time.monotonic() >= deadline:
            raise AssertionError(message)
        time.sleep(0.1)
    return value


def stored_with(home: str | os.PathLike[str], value: str) -> list[str]:
    """Files under the daemon's home that hold `value`. The daemon keeps
    writing (kernel bundles land in a temporary copy that is renamed), so an
    entry that disappears during the walk is skipped; unreadable files
    (credential backups are 0000) cannot leak to another reader either."""
    needle = value.encode()
    found = []
    for directory, _, names in os.walk(home):
        for name in names:
            path = Path(directory, name)
            try:
                if path.is_file() and needle in path.read_bytes():
                    found.append(str(path))
            except FileNotFoundError, PermissionError:
                continue
    return found


def release_fifo(path: str | os.PathLike[str]) -> bool:
    """Let a job blocked reading one byte from the fifo at `path` go on. True
    once a reader had it open and got its byte; False while none has it open
    yet, so callers retry: `wait_until(lambda: release_fifo(gate), ...)`.
    A reader that closes between the open and the write (a released job
    exiting while a cleanup releases it again) got no byte either."""
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as failure:
        if failure.errno == errno.ENXIO:
            return False
        raise
    try:
        os.write(descriptor, b"x")
    except BrokenPipeError:
        return False
    finally:
        os.close(descriptor)
    return True


# An ssh that runs its command right here, under a login shell that does the
# same, so a cell's remote.connect("loopback") boots, stages and talks to a
# real remote kernel.
_LOOPBACK_SSH = """#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
exec sh -c "$*"
"""
_LOOPBACK_LOGIN = '#!/bin/sh\n[ "$1" = -l ] && shift\nexec /bin/sh "$@"\n'
# The start of a cell that binds `rem` to a loopback remote connection.
LOOPBACK_REMOTE = f"""import os
os.makedirs("bin", exist_ok=True)
for name, script in (("ssh", {_LOOPBACK_SSH!r}), ("loginsh", {_LOOPBACK_LOGIN!r})):
    with open(f"bin/{{name}}", "w") as file:
        file.write(script)
    os.chmod(f"bin/{{name}}", 0o755)
os.environ["SHELL"] = os.path.abspath("bin/loginsh")
os.environ["PATH"] = os.path.abspath("bin") + os.pathsep + os.environ["PATH"]
from runpy import run_path
from unittest.mock import patch
from urllib.request import build_opener
release = run_path(
    {str(ROOT / "test/fixtures/uv_release/uv_release_support.py")!r}
)["UvRelease"]
with patch("urllib.request.urlopen", build_opener(release()).open):
    rem = await remote.connect("loopback")
"""


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def snapshot_daemon() -> None:
    """Compile the daemon once for the run and boot every test daemon from a
    copy, not through `gleam run` (see test/snapshot-daemon.sh). test.sh
    snapshots once for every suite and passes it as ALBEDO_TEST_DAEMON."""
    global _executable
    _executable = os.environ.get("ALBEDO_TEST_DAEMON")
    if _executable:
        return
    # The daemon checks a relay with the pairing helper. test.sh exports the
    # one it built; a direct run builds it the same way.
    if not os.environ.get("ALBEDO_IROH_BIN"):
        helper = subprocess.run(
            [str(ROOT / "test/iroh-helper.sh")], text=True, capture_output=True
        )
        if helper.returncode:
            raise RuntimeError("building the pairing helper failed:\n" + helper.stderr)
        os.environ["ALBEDO_IROH_BIN"] = helper.stdout.strip()
    result = subprocess.run(
        [str(ROOT / "test/snapshot-daemon.sh"), tempfile.mkdtemp(prefix="daemon-")],
        text=True,
        capture_output=True,
    )
    if result.returncode:
        raise RuntimeError("building the daemon failed:\n" + result.stderr)
    _executable = result.stdout.strip()


def current_daemon() -> Daemon:
    """The daemon the runner gave this thread."""
    daemon = getattr(_current, "daemon", None)
    if daemon is None:
        raise RuntimeError("run E2E tests through e2e/run.py")
    return daemon


def peer_daemon(name: str, prepare: Callable[[Daemon], Any] | None = None) -> Daemon:
    """Boot and return a second daemon the running test owns, such as the
    target of a move: a private home on the run's daemon snapshot, offline,
    without a standby, stopping with this process. ``prepare(daemon)`` runs
    before it boots. The runner discards it when the test ends, failed or not."""
    current_daemon()
    peer = Daemon(name)
    peer.env["ALBEDO_STANDBY"] = "0"
    peer.boot_action = prepare
    # Owned before it boots, so a boot that fails half way is still discarded.
    _current.peers.append(peer)
    peer.boot()
    return peer


def failure_log(daemon: Daemon, offset: int) -> str:
    """The daemon's log from offset on, then each peer's, read before
    teardown removes their homes."""
    tails = [log_tail(daemon.home / "daemon.log", offset)]
    for peer in _current.peers:
        tail = log_tail(peer.home / "daemon.log")
        if tail:
            tails.append(f"peer daemon {peer.root.name}:\n{tail}")
    return "\n".join(tail for tail in tails if tail)


@contextlib.contextmanager
def on_daemon(daemon: Daemon) -> Generator[Daemon]:
    """Run fixtures created on this thread against daemon."""
    previous = getattr(_current, "daemon", None)
    _current.daemon = daemon
    _current.fixtures = []
    _current.providers = []
    _current.peers = []
    try:
        yield daemon
    finally:
        _current.daemon = previous
        _current.fixtures = []
        _current.providers = []
        _current.peers = []


def finish_test() -> None:
    """Stop owned session trees before releasing their scripted providers."""
    daemon = current_daemon()
    failures = []
    try:
        if daemon.concurrent:
            for fixture in _current.fixtures:
                try:
                    fixture.cleanup()
                except Exception as error:  # noqa: BLE001
                    failures.append(error)
        elif daemon.serial and daemon.booted and not daemon.spent:
            daemon.reuse()
            for fixture in _current.fixtures:
                shutil.rmtree(fixture.workspace, ignore_errors=True)
        else:
            daemon.discard()
    except Exception as error:  # noqa: BLE001
        failures.append(error)
    finally:
        for peer in _current.peers:
            try:
                peer.discard()
            except Exception as error:  # noqa: BLE001
                failures.append(error)
        for provider in _current.providers:
            try:
                provider.release()
            except Exception as error:  # noqa: BLE001
                failures.append(error)
    if failures:
        raise ExceptionGroup("fixture teardown failed", failures)


def shutdown() -> None:
    """Stop every daemon, then the provider server."""
    # The run is over and no test watches these daemons stop, so none is
    # drained: a graceful stop sits out OTP's one-second pause for buffered
    # output (user_sup:terminate/2), and the shared daemon's drain of every
    # session takes longer still. Their kernels exit with them.
    for daemon in list(_daemons):
        daemon.kill()
    for daemon in list(_daemons):
        daemon.shutdown()
    stop_standbys()
    fake_provider.close()


def stop_standbys() -> None:
    """Kill the run's standbys; each would also end with this process."""
    for record in STANDBY_DIR.glob("*.json"):
        try:
            pid = json.loads(record.read_text())["pid"]
            command = subprocess.run(
                ["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True
            ).stdout
            # A record of a standby that died unannounced may name a reused pid.
            if "albedo@@main" in command:
                os.kill(pid, signal.SIGKILL)
        except OSError, ValueError, KeyError:
            pass
    shutil.rmtree(STANDBY_DIR, ignore_errors=True)


atexit.register(shutdown)


def _write_config(path: Path, value: Any) -> None:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        json.dump(value, output)
        temporary = output.name
    os.replace(temporary, path)


class Albedo:
    """A test's workspace and provider profile on the daemon the runner gave it."""

    def __init__(
        self,
        provider: fake_provider.Provider | None = None,
        *,
        protocol: str = "chat_completions",
        providers: dict[str, Any] | None = None,
        prepare: Callable[[Albedo], Any] | None = None,
    ) -> None:
        self.provider = provider or Provider(lambda _request: text("ok"))
        self._owns_provider = provider is None
        self.protocol = protocol
        self.providers = providers
        self.prepare = prepare
        self._sessions: set[str] = set()

    def __enter__(self) -> Self:
        self.daemon = daemon = current_daemon()
        with daemon.lock:
            self.root, self.home, self.env = daemon.root, daemon.home, daemon.env
            self.workspace = Path(tempfile.mkdtemp(prefix="workspace-", dir=self.root))
            _current.fixtures.append(self)
            self._concurrent = daemon.concurrent
            before = None
            if daemon.booted and daemon.serial:
                # The prepare step must arrive where the first test's did,
                # starting from where that one started.
                before = daemon.settings()
                daemon.env.clear()
                daemon.env.update(daemon.pristine_env)
            if self.prepare:
                self.prepare(self)
            if before is not None:
                after = daemon.settings()
                env = daemon.env.keys() | daemon.booted_env.keys()
                changed = sorted(
                    {k for k in env if daemon.env.get(k) != daemon.booted_env.get(k)}
                    | {
                        k
                        for k in after.keys() | before.keys()
                        if after.get(k) != before.get(k)
                    }
                )
                daemon.env.clear()
                daemon.env.update(daemon.booted_env)
                if changed:
                    raise AssertionError(
                        f"prepare set {changed} unlike the first test on this "
                        "daemon its class shares; mark the test @exclusive"
                    )
            if not (self.home / "extensions.json").exists():
                self.write_extensions({})
            default_name = (
                f"fixture-{self.provider.route}" if self._concurrent else "fixture"
            )
            configured: dict[str, Any] = (
                self.providers
                if self.providers is not None
                else {
                    default_name: {
                        "extension": "openai",
                        "baseUrl": self.provider.url,
                        "apiKey": "fixture-key",
                        "model": "fixture-model",
                        "protocol": self.protocol,
                    }
                }
            )
            self.profile = next(iter(configured), None)
            if configured:
                current: dict[str, Any] = (
                    json.loads((self.home / "config.json").read_text())
                    if self._concurrent and (self.home / "config.json").exists()
                    else {"providers": {}}
                )
                current["providers"].update(configured)
                current["active"] = (
                    current.get("active", self.profile)
                    if self._concurrent
                    else self.profile
                )
                _write_config(self.home / "config.json", current)
            elif not self._concurrent and (self.home / "config.json").exists():
                (self.home / "config.json").unlink()
            if not daemon.booted:
                daemon.boot()
            return self

    @property
    def connection(self) -> Any:
        return self.daemon.connection

    @property
    def base(self) -> Any:
        return self.daemon.base

    def restart(
        self, *, crash: bool = False, prepare: Callable[[Albedo], Any] | None = None
    ) -> None:
        """Restart the daemon; optionally prepare offline storage fixtures."""
        self.daemon.restart(
            crash=crash, prepare=None if prepare is None else lambda: prepare(self)
        )

    def _fail(self, message: str) -> Never:
        self.daemon._fail(message)

    def api(
        self,
        path: str,
        body: Any = None,
        *,
        method: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> http.client.HTTPResponse:
        response = self.daemon.api(path, body, method=method, headers=headers)
        if method == "PUT" and isinstance(body, dict) and body.get("kind") == "new":
            self._sessions.add(path.split("?")[0].rsplit("/", 1)[-1])
        return response

    def cli(self, *args: str) -> str:
        return self.daemon.cli(*args)

    def write_extensions(self, settings: dict[str, Any]) -> None:
        """Replace extensions.json, keeping the daemon offline in whatever
        catalog settings leave out."""
        merged = {
            name: {**OFFLINE.get(name, {}), **value}
            if name in OFFLINE and isinstance(value, dict)
            else value
            for name, value in {**OFFLINE, **settings}.items()
        }
        (self.home / "extensions.json").write_text(json.dumps(merged))

    def store_secrets(self, section: str, value: Any) -> None:
        """Replaces one creds.json section, where the daemon keeps every secret."""
        path = self.home / "creds.json"
        creds = json.loads(path.read_text()) if path.exists() else {}
        creds[section] = value
        path.write_text(json.dumps(creds))
        path.chmod(0o600)

    def session(
        self, workspace: str | Path | None = None, *, name: str | None = None
    ) -> str:
        session_id = operation_id()
        with self.api(
            f"/sessions/{session_id}",
            {
                "kind": "new",
                "workspace": str(workspace or self.workspace),
                "provider_profile": self.profile,
                "name": name,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            created = json.load(response)
        assert created["id"] == session_id, created
        assert created["provider_profile"] == self.profile, created
        return session_id

    def patch_session(
        self, session_id: str, body: dict[str, Any], *, etag: str | None = None
    ) -> tuple[Any, Any]:
        route = f"/sessions/{session_id}/configuration"
        if etag is None:
            with self.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
        with self.api(
            route, body, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response), response.headers["ETag"]

    def compact(
        self,
        session_id: str,
        intent: dict[str, Any] | None = None,
        *,
        action_id: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> Any:
        """Wait for an identified compaction while preserving its receipt identity."""
        route = f"/sessions/{session_id}/compactions/{action_id or operation_id()}"
        with self.api(route, intent or {}, method="PUT", headers=headers) as response:
            receipt = json.load(response)
        deadline = time.monotonic() + 200
        while receipt["state"] == "running":
            if time.monotonic() >= deadline:
                self._fail(f"compaction did not settle: {receipt}")
            time.sleep(0.05)
            with self.api(route, headers=headers) as response:
                receipt = json.load(response)
        assert receipt["state"] == "completed", receipt
        return receipt["result"]

    def prompt(self, session_id: str, content: str) -> http.client.HTTPResponse:
        return self.api(
            f"/sessions/{session_id}/inputs/{operation_id()}",
            {"kind": "message", "text": content},
            method="PUT",
        )

    def idle(self, session_id: str, timeout: float = 30) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        snapshot = None
        while time.monotonic() < deadline:
            try:
                with self.api(f"/sessions/{session_id}?tail=0") as response:
                    snapshot = json.load(response)
            except urllib.error.HTTPError as failure:
                if failure.code != 503:
                    raise
                snapshot = json.load(failure)
            else:
                if (
                    snapshot["status"]["phase"] == "idle"
                    and not snapshot["pending_inputs"]
                ):
                    return snapshot
            time.sleep(0.05)
        self._fail(f"session did not settle: {snapshot}")

    def stream_page(
        self,
        session_id: str,
        after: dict[str, Any] | None = None,
        *,
        tail: int | None = None,
    ) -> dict[str, Any]:
        query: dict[str, Any] = {}
        if after is not None:
            query = {
                "after_generation": after["generation"],
                "after_seq": after["cursor"],
            }
        if tail is not None:
            query["tail"] = tail
        suffix = "?" + urllib.parse.urlencode(query) if query else ""
        with self.api(
            f"/sessions/{session_id}/events{suffix}",
            headers={"Accept": "text/event-stream"},
        ) as response:
            for line in response:
                if line.startswith(b"data: "):
                    return json.loads(line[6:])
        self._fail("stream closed before its first batch")

    def history(self, session_id: str) -> dict[str, Any]:
        with self.api(f"/sessions/{session_id}/history") as response:
            return json.load(response)

    def family_revision(self, session_id: str) -> Any:
        return self.daemon.family_revision(session_id)

    def delete_tree(self, session: str) -> dict[str, Any] | None:
        return self.daemon.delete_tree(session)

    def cleanup(self) -> None:
        failures = []

        def delete(roots: Iterable[str]) -> None:
            for session in roots:
                try:
                    outcome = self.delete_tree(session)
                    if outcome and outcome["state"] != "complete":
                        raise AssertionError(f"fixture deletion incomplete: {outcome}")
                except Exception as failure:  # noqa: BLE001
                    failures.append(failure)

        delete(self._sessions)
        # Peers its sessions started are roots of their own in its workspace.
        try:
            delete(self._workspace_roots())
        except Exception as failure:  # noqa: BLE001
            failures.append(failure)
        if failures:
            raise ExceptionGroup("session teardown failed", failures)
        shutil.rmtree(self.workspace, ignore_errors=True)

    def _workspace_roots(self) -> list[str]:
        query = urllib.parse.urlencode({"workspace": str(self.workspace), "limit": 100})
        with self.api(f"/sessions?{query}") as response:
            return [item["id"] for item in json.load(response)["items"]]

    def __exit__(self, *_exc: Any) -> None:
        if self._owns_provider:
            self.provider.close()
