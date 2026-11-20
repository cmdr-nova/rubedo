"""Transcript paging and what the transcript keeps, through the real daemon."""

from contextlib import closing
from dataclasses import dataclass
import http.client
import http.server
from collections.abc import Callable
import json
import os
from pathlib import Path
import resource
import shutil
import shlex
import signal
import socket
import sqlite3
import subprocess
import threading
import time
import unittest
import urllib.error
import urllib.parse

import harness

from inspect_support import Inspection
from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    exclusive,
    operation_id,
    python,
    text,
)

# More client connections than a macOS shell's default open-file limit.
CONNECTIONS = 300


def kill_listener_supervisor(app, port, *, hold=False):
    """Kill the supervisor of the daemon's listener on `port` over Erlang
    distribution and return its pid: the keeper labels itself
    `albedo_listener` with the port, and the supervisor is its one
    proc_lib-started link. With `hold`, a process in the daemon takes the port
    as soon as it is free, so every restart finds it in use."""
    expression = (
        f"Port = {int(port)}, "
        f'Label = {{albedo_listener, <<"{int(port)}">>}}, '
        "[Keeper] = Call(lists, filter, [fun(P) -> "
        "(catch proc_lib:get_label(P)) =:= Label "
        "end, Call(erlang, processes, [])]), "
        "{links, Links} = Call(erlang, process_info, [Keeper, links]), "
        "[Listener] = Call(lists, filter, "
        "[fun(P) -> proc_lib:initial_call(P) =/= false end, Links]), "
        "Hold = fun Hold() -> case gen_tcp:listen(Port, [{ip, loopback}]) of "
        "{ok, _} -> receive after infinity -> ok end; "
        "{error, eaddrinuse} -> timer:sleep(5), Hold() end end, "
        "_ = Call(erlang, spawn, [fun() -> exit(Listener, kill), "
        f"{'Hold()' if hold else 'ok'} end]), "
        'io:format("~w", [Listener])'
    )
    return Inspection(app).evaluate(expression).strip()


@dataclass
class HeldCatalog:
    url: str
    release: Callable[[], None]


def held_catalog():
    """A local models catalog whose every request waits until it is released."""
    released = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def do_GET(self):
            released.wait()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()

    def release():
        released.set()
        server.shutdown()
        server.server_close()

    return HeldCatalog(f"http://127.0.0.1:{server.server_port}/api.json", release)


def read_response_details(connection):
    """Read one known-length HTTP response from a raw socket."""
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = connection.recv(65536)
        if not chunk:
            raise AssertionError("connection closed before a response")
        head += chunk
    lines = head.split(b"\r\n\r\n", 1)
    body = lines[1] if len(lines) > 1 else b""
    length = 0
    headers = {}
    for line in lines[0].split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        name = name.strip().lower()
        headers[name.decode()] = value.strip().decode()
        if name == b"content-length":
            length = int(value.strip())
    while len(body) < length:
        chunk = connection.recv(65536)
        if not chunk:
            raise AssertionError("connection closed mid-body")
        body += chunk
    return int(lines[0].split(b" ")[1]), headers, body


def read_response(connection):
    return read_response_details(connection)[0]


def refused_request(app, path, headers, *, method="PUT"):
    """Send only headers and require a refusal and closure within two seconds."""
    address = urllib.parse.urlsplit(app.base)
    head = (
        f"{method} {path} HTTP/1.1\r\n"
        f"Host: {address.netloc}\r\n"
        + "".join(f"{name}: {value}\r\n" for name, value in headers.items())
        + "\r\n"
    ).encode()
    with socket.create_connection(
        (address.hostname, address.port), timeout=2
    ) as connection:
        connection.sendall(head)
        result = read_response_details(connection)
        try:
            closed = connection.recv(1) == b""
        except ConnectionResetError:
            closed = True
        if not closed:
            raise AssertionError("refusal left the connection open")
        return result


def delayed_request(app, method, path, body, headers):
    """Split the headers and delay the body, then reuse the connection."""
    address = urllib.parse.urlsplit(app.base)
    token = app.connection["token"]
    head = (
        f"{method} {path} HTTP/1.1\r\n"
        f"Host: {address.netloc}\r\n"
        + "".join(f"{name}: {value}\r\n" for name, value in headers.items())
        + f"Content-Type: application/json\r\n"
        f"Content-Length: {len(body)}\r\n\r\n"
    ).encode()
    connection = socket.create_connection((address.hostname, address.port), timeout=20)
    try:
        connection.sendall(head[:17])
        time.sleep(0.01)
        connection.sendall(head[17:])
        time.sleep(0.05)
        connection.sendall(body)
        first = read_response(connection)
        connection.sendall(
            (
                f"GET /server HTTP/1.1\r\n"
                f"Host: {address.netloc}\r\n"
                f"Authorization: Bearer {token}\r\n\r\n"
            ).encode()
        )
        return first, read_response(connection)
    finally:
        connection.close()


class DaemonTest(unittest.TestCase):
    def test_server_reports_the_sealed_build_identity(self):
        assert harness._executable is not None
        stamp = Path(harness._executable).parent / "albedo" / ".build-digest-v2"
        expected = stamp.read_text().strip()
        self.assertRegex(expected, r"^[0-9a-f]{64}$")
        with Albedo() as app:
            with app.api("/server") as response:
                self.assertEqual(json.load(response)["digest"], expected)

    @exclusive
    def test_empty_kernel_discovery_does_not_start_an_interpreter(self):
        def prepare(app):
            original = shutil.which("python3", path=app.env["PATH"])
            assert original is not None, "python3 is required by the E2E harness"
            directory = app.root / "probe-bin"
            directory.mkdir()
            wrapper = directory / "python3"
            wrapper.write_text(
                "#!/bin/sh\n"
                f"printf '%s\\n' \"$*\" >> {shlex.quote(str(app.root / 'python-calls'))}\n"
                f'exec {shlex.quote(original)} "$@"\n'
            )
            wrapper.chmod(0o755)
            app.env.update(
                ALBEDO_KERNEL_PYTHON=str(wrapper),
                PATH=f"{directory}{os.pathsep}{app.env['PATH']}",
                ALBEDO_KERNEL_SPARES="0",
            )

        with Albedo(prepare=prepare) as app:
            calls = app.root / "python-calls"
            self.assertFalse(
                calls.exists(), calls.read_text() if calls.exists() else ""
            )
            (app.home / "run").mkdir(exist_ok=True)
            app.restart()
            self.assertFalse(
                calls.exists(), calls.read_text() if calls.exists() else ""
            )

    def test_history_pages_recover_older_turns_once(self):
        provider = Provider(lambda _request: text("answer"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            for message in ("oldest prompt", "middle prompt", "newest prompt"):
                app.prompt(session, message).close()
                app.idle(session)

            pages = []
            next_page = None
            while True:
                query = {"limit": 2}
                if next_page is not None:
                    query["next"] = next_page
                with app.api(
                    f"/sessions/{session}/history?" + urllib.parse.urlencode(query)
                ) as response:
                    page = json.load(response)
                pages.append(page)
                if page["older"] is None:
                    break
                self.assertIsInstance(page["older"], str)
                self.assertNotEqual(page["older"], next_page)
                next_page = page["older"]
            prompts = [
                [
                    part["text"]
                    for entry in page["items"]
                    if entry["kind"] == "user"
                    for part in entry["content"]
                    if part["kind"] == "text"
                ]
                for page in pages
            ]
            self.assertEqual(
                [turn for turn in prompts if turn],
                [["newest prompt"], ["middle prompt"], ["oldest prompt"]],
            )
            self.assertIsNone(pages[-1]["older"])

    # exclusive: restarts the daemon
    @exclusive
    def test_a_clean_restart_leaves_no_registry_crash_loop(self):
        # Shutdown closes the store before the VM halts, and the supervisor
        # may restart the registry inside that window; its init used to panic
        # on the closed store ten times before the supervisor gave up. What
        # holds the VM open long enough to lose the race is a models catalog
        # fetch still in flight, so the restart runs against a local catalog
        # that never answers; the fixture config itself stays, so later
        # fixtures keep their provider.
        provider = Provider(lambda _request: text("answer"))
        self.addCleanup(provider.close)
        catalog = held_catalog()
        self.addCleanup(catalog.release)
        with Albedo(provider) as app:
            settings = json.loads((app.home / "extensions.json").read_text())
            settings["models"] = {"url": catalog.url}
            (app.home / "extensions.json").write_text(json.dumps(settings))
            (app.home / "models.json").unlink(missing_ok=True)
            log = app.home / "daemon.log"
            before = log.stat().st_size if log.exists() else 0
            app.restart()
            app.restart()
            tail = log.read_text(errors="replace")[before:]
            for marker in ("Noproc", "reached_max_restart_intensity", "callee exited"):
                self.assertNotIn(marker, tail)

    # exclusive: enables daemon inspection, kills the registry and stops the daemon
    @exclusive
    def test_sigterm_after_a_registry_restart_still_drains(self):
        # The signal handler outlives the registry it was installed beside, so
        # it has to reach the registry by name: one that kept the first pid
        # would find it dead and skip the drain.
        with Albedo(
            prepare=lambda app: app.daemon.env.update(ALBEDO_INSPECT="1")
        ) as app:
            pid = app.connection["pid"]
            restarted = Inspection(app).evaluate(
                '[Name] = [N || N <- Call(erlang, registered, []), lists:prefix("albedo_registry$", atom_to_list(N))], '
                "Old = Call(erlang, whereis, [Name]), "
                "true = Call(erlang, exit, [Old, kill]), "
                "Wait = fun W(0) -> error(registry_not_restarted); "
                "W(Tries) -> case Call(erlang, whereis, [Name]) of "
                "New when is_pid(New), New =/= Old -> New; "
                "_ -> timer:sleep(20), W(Tries - 1) end end, "
                'io:format("~w", [Wait(500)])'
            )
            self.assertTrue(restarted.startswith("<"), restarted)
            log = app.home / "daemon.log"
            offset = log.stat().st_size
            os.kill(pid, signal.SIGTERM)
            # The backstop forces a halt after 15 s, with room for scheduling.
            if not app.daemon._gone(timeout=20):
                self.fail("the daemon outlived SIGTERM")
            tail = log.read_text(errors="replace")[offset:]
            drains = [
                line for line in tail.splitlines() if line.startswith("shutdown: ")
            ]
            self.assertEqual(len(drains), 1, tail)
            self.assertNotIn("SIGTERM received - shutting down", tail)

    # exclusive: writes an unreadable transcript row and restarts the daemon
    @exclusive
    def test_an_unreadable_transcript_row_is_healed_at_startup(self):
        # Startup indexes and classifies rows saved before those columns
        # existed. One it could not decode stopped the boot, and every later
        # boot at the same row. It now becomes a note, its bytes set aside.
        provider = Provider(lambda _request: text("answer"))
        self.addCleanup(provider.close)
        unreadable = b"not a transcript item"
        with Albedo(provider) as app:
            healthy = app.session()
            app.prompt(healthy, "hello").close()
            app.idle(healthy)
            broken = app.session()
            with closing(sqlite3.connect(app.home / "albedo.sqlite")) as db:
                seq = db.execute(
                    "INSERT INTO transcript(session,payload) VALUES(?,?) RETURNING seq",
                    (broken, unreadable),
                ).fetchone()[0]
                db.commit()
            app.restart()
            self.assertIn("answer", json.dumps(app.history(healthy)))
            self.assertIn(
                f"could not be read and was set aside (row {seq})",
                json.dumps(app.history(broken)),
            )
            with closing(sqlite3.connect(app.home / "albedo.sqlite")) as db:
                kept = db.execute(
                    "SELECT seq,session,payload FROM transcript_quarantine"
                ).fetchall()
            self.assertEqual(kept, [(seq, broken, unreadable)])
            app.restart()
            self.assertIn("answer", json.dumps(app.history(healthy)))
            # The set-aside bytes belong to their session and go with it.
            resource = f"/sessions/{broken}/configuration"
            with app.api(resource) as response:
                validator = response.getheader("ETag")
                response.read()
            with app.api(
                resource.removesuffix("/configuration"),
                method="DELETE",
                headers={"If-Match": validator},
            ) as response:
                self.assertEqual(json.load(response)["state"], "complete")
            with closing(sqlite3.connect(app.home / "albedo.sqlite")) as db:
                self.assertEqual(
                    db.execute("SELECT COUNT(*) FROM transcript_quarantine").fetchone(),
                    (0,),
                )

    # exclusive: shuts down and restarts the daemon
    @exclusive
    def test_requests_during_a_restart_are_answered_not_crashed(self):
        # Shutdown closes each session and then the store before the VM halts,
        # and requests keep arriving meanwhile: ones queued behind the drain
        # used to die with the registry ("callee exited"), and later ones
        # found no registry at all. Kernels make the drain take a while, a
        # held catalog fetch keeps the VM up past the store, and a second
        # shutdown must not start a second drain.
        def script(request):
            called = any(
                message.get("role") == "tool" for message in request["messages"]
            )
            return text("done") if called else python("x = 1")

        provider = Provider(script)
        self.addCleanup(provider.close)
        catalog = held_catalog()
        self.addCleanup(catalog.release)
        with Albedo(provider) as app:
            settings = json.loads((app.home / "extensions.json").read_text())
            settings["models"] = {"url": catalog.url}
            (app.home / "extensions.json").write_text(json.dumps(settings))
            (app.home / "models.json").unlink(missing_ok=True)
            sessions = [app.session() for _ in range(3)]
            for session in sessions:
                app.prompt(session, "keep a variable").close()
            for session in sessions:
                app.idle(session)
            log = app.home / "daemon.log"
            before = log.stat().st_size if log.exists() else 0

            stop = threading.Event()
            paths = [
                ("GET", "/sessions", None),
                ("GET", "/providers/fixture/models", None),
            ]
            for session in sessions:
                paths += [
                    ("GET", f"/sessions/{session}?tail=0", None),
                    ("GET", f"/sessions/{session}/history?view=checkpoints", None),
                    ("GET", f"/sessions?parent_id={session}", None),
                    ("GET", f"/sessions/{session}/configuration", None),
                ]

            # One kept-alive connection per worker, reopened only when the
            # daemon drops it: a fresh socket per request exhausts the host's
            # ephemeral ports within seconds, which fails every other
            # connection on the machine, live sessions included.
            def hammer(base, token):
                address = urllib.parse.urlsplit(base)
                headers = {
                    "Authorization": "Bearer " + token,
                    "Content-Type": "application/json",
                }
                connection = None
                while not stop.is_set():
                    for method, path, body in paths:
                        try:
                            connection = connection or http.client.HTTPConnection(
                                address.hostname, address.port, timeout=20
                            )
                            payload = None if body is None else json.dumps(body)
                            connection.request(method, path, payload, headers)
                            connection.getresponse().read()
                        except (http.client.HTTPException, OSError):
                            if connection:
                                connection.close()
                            connection = None
                            stop.wait(0.01)
                if connection:
                    connection.close()

            workers = [
                threading.Thread(
                    target=hammer, args=(app.base, app.connection["token"])
                )
                for _ in range(6)
            ]
            for worker in workers:
                worker.start()
            try:
                # restart() asks again while the first drain runs.
                with app.api("/server") as response:
                    instance_id = json.load(response)["instance_id"]
                app.api("/server/shutdown", {"instance_id": instance_id}).close()
                app.restart()
            finally:
                stop.set()
                for worker in workers:
                    worker.join()
            tail = log.read_text(errors="replace")[before:]
            for marker in (
                "Noproc",
                "callee exited",
                "Callee subject had no owner",
                "reached_max_restart_intensity",
            ):
                self.assertNotIn(marker, tail)

    # exclusive: shuts down and restarts the daemon
    @exclusive
    def test_store_readers_on_a_timer_stop_before_the_store_closes(self):
        # The Discord manager rereads its bots every two seconds, with or
        # without a bot. Shutdown used to close the store under it: its next
        # read crashed it, and each restart read again at once until its
        # supervisor gave up (reached_max_restart_intensity). The probe holds
        # the reader pool closing for three seconds, so a tick always lands
        # in the close.
        with Albedo(prepare=lambda app: app.env.update(ALBEDO_INSPECT="1")) as app:
            probe = Inspection(
                app, Path(__file__).with_name("albedo_store_close_probe.erl")
            )
            log = app.home / "daemon.log"
            before = log.stat().st_size
            self.assertEqual(probe.call_json("hold_json"), {"held": True})
            app.restart()
            tail = log.read_text(errors="replace")[before:]
            for marker in ("the store stopped", "reached_max_restart_intensity"):
                self.assertNotIn(marker, tail)

    def test_a_late_request_body_keeps_the_keep_alive_connection(self):
        # mist parses every later TCP read as the next keep-alive request, so
        # a route that answers without reading its request body leaves those
        # bytes to that parser: a body arriving after its headers reads as a
        # new request, fails, and the connection closes without a response,
        # taking the client's next request with it. The router reads the body
        # up front, so a split write cannot cost the connection.
        provider = Provider(lambda _request: text("answer"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            token = app.connection["token"]
            session = app.session()
            interrupt = f"/sessions/{session}/interrupt"

            # Every shape that answers without reading its body: a plain
            # route, an ignored POST body, an unknown route, and a route that
            # answers a session actor call.
            for method, path, body, status in (
                ("GET", "/server", b"{}", 200),
                ("GET", "/nope", b"{}", 404),
                ("PUT", f"/sessions/{session}/visits/{operation_id()}", b"{}", 200),
                ("POST", "/nope", b"{}", 404),
                ("POST", interrupt, b'{"run_id":null,"through_input_order":0}', 200),
            ):
                with self.subTest(f"{method} {path}"):
                    self.assertEqual(
                        delayed_request(
                            app,
                            method,
                            path,
                            body,
                            {"Authorization": "Bearer " + token},
                        ),
                        (status, 200),
                    )

    def test_pipelined_requests_answer_the_first_and_close(self):
        # Mist cannot keep bytes read past a request for its next read, so
        # a request sent behind another in one write used to become part of
        # the first body: 400 for GET and chunked, 500 for a fixed length.
        with Albedo() as app:
            token = app.connection["token"]
            session = app.session()
            address = urllib.parse.urlsplit(app.base)
            head = f"Host: {address.netloc}\r\nAuthorization: Bearer {token}\r\n"
            get = f"GET /server HTTP/1.1\r\n{head}\r\n".encode()
            for name, framing, body in (
                ("get", None, b""),
                ("fixed", "Content-Length: 2", b"{}"),
                ("chunked", "Transfer-Encoding: chunked", b"2\r\n{}\r\n0\r\n\r\n"),
            ):
                with self.subTest(name):
                    if framing is None:
                        first = get
                    else:
                        visit = f"/sessions/{session}/visits/{operation_id()}"
                        first = (
                            f"PUT {visit} HTTP/1.1\r\n{head}"
                            f"Content-Type: application/json\r\n{framing}\r\n\r\n"
                        ).encode() + body
                    with socket.create_connection(
                        (address.hostname, address.port), timeout=5
                    ) as connection:
                        connection.sendall(first + get)
                        status, headers, _ = read_response_details(connection)
                        self.assertEqual(status, 200)
                        self.assertEqual(headers["connection"], "close")
                        self.assertEqual(connection.recv(1), b"")

    def test_empty_and_incomplete_bodies_are_handled_at_ingress(self):
        with Albedo() as app:
            token = {"Authorization": "Bearer " + app.connection["token"]}
            session = app.session()
            before = app.history(session)
            self.assertEqual(
                delayed_request(app, "GET", "/server", b"", token), (200, 200)
            )
            address = urllib.parse.urlsplit(app.base)
            with socket.create_connection(
                (address.hostname, address.port), timeout=2
            ) as connection:
                connection.sendall(
                    (
                        f"PUT /sessions/{session}/inputs/{operation_id()} HTTP/1.1\r\n"
                        f"Host: {address.netloc}\r\n"
                        f"Authorization: {token['Authorization']}\r\n"
                        "Content-Length: 2\r\n\r\n{"
                    ).encode()
                )
                connection.shutdown(socket.SHUT_WR)
                # Mist closes the socket when its body read encounters EOF.
                self.assertEqual(connection.recv(1), b"")
            self.assertEqual(app.history(session), before)

    def test_core_refuses_before_reading_withheld_bodies(self):
        provider = Provider(lambda _request: text("answer"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            token = {"Authorization": "Bearer " + app.connection["token"]}
            session = app.session()
            before = app.history(session)
            path = f"/sessions/{session}/inputs/{operation_id()}"
            for authorization in ({}, {"Authorization": "Bearer wrong"}):
                for length in ("2", "72200001", "invalid"):
                    with self.subTest(authorization=authorization, length=length):
                        status, headers, body = refused_request(
                            app, path, {**authorization, "Content-Length": length}
                        )
                        self.assertEqual(status, 401)
                        self.assertEqual(json.loads(body)["status"], 401)
                        self.assertEqual(headers["www-authenticate"].lower(), "bearer")
            for framing in (
                {"Content-Length": "72200001"},
                {"Content-Length": "invalid"},
                {"Transfer-Encoding": "chunked"},
            ):
                with self.subTest(origin_framing=framing):
                    status, _, _ = refused_request(
                        app,
                        path,
                        {**token, **framing, "Origin": "https://attacker.example"},
                    )
                    self.assertEqual(status, 403)
            self.assertEqual(app.history(session), before)
            self.assertFalse(provider.requests)

    def test_core_rejects_unsupported_and_oversized_body_framing(self):
        with Albedo() as app:
            session = app.session()
            before = app.history(session)
            token = {"Authorization": "Bearer " + app.connection["token"]}
            for framing, expected_status in (
                ({"Transfer-Encoding": "chunked", "Content-Length": "2"}, 400),
                ({"Transfer-Encoding": "identity", "Content-Length": "0"}, 400),
                ({"Content-Length": "-1"}, 400),
                ({"Content-Length": "+1"}, 400),
                ({"Content-Length": "1x"}, 400),
                ({"Content-Length": "100200001"}, 413),
            ):
                with self.subTest(framing=framing):
                    status, _, body = refused_request(
                        app,
                        f"/sessions/{session}/inputs/{operation_id()}",
                        {**token, **framing},
                    )
                    self.assertEqual(status, expected_status)
                    if framing.get("Transfer-Encoding") == "identity":
                        self.assertEqual(json.loads(body)["code"], "invalid_request")
            self.assertEqual(app.history(session), before)

            input_id = operation_id()
            resource = f"/sessions/{session}/inputs/{input_id}"
            payload = {"kind": "message", "text": "identity encoded input"}
            status, _, _ = refused_request(
                app,
                resource,
                {"Content-Encoding": "gzip", "Content-Length": "100"},
            )
            self.assertEqual(status, 401)
            with self.assertRaises(urllib.error.HTTPError) as caught:
                app.api(
                    resource,
                    payload,
                    method="PUT",
                    headers={"Content-Encoding": "gzip"},
                )
            self.assertEqual(caught.exception.code, 415)
            self.assertEqual(
                json.load(caught.exception)["code"], "unsupported_encoding"
            )
            self.assertEqual(app.history(session), before)
            with app.api(
                resource,
                payload,
                method="PUT",
                headers={"Content-Encoding": "identity"},
            ) as response:
                self.assertEqual(response.status, 202)
            app.idle(session)

    # exclusive: changes daemon startup open-file limits
    @exclusive
    def test_a_daemon_started_from_a_macos_shell_answers_hundreds_of_connections(self):
        # macOS starts a shell at a soft limit of 256 open files. The CLI, like
        # any Go program, lifts its own limit but starts children on the
        # original one, and a few hundred client connections would then run
        # the daemon out of files and take its listener down mid-accept.
        hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]

        def prepare(app):
            app.daemon.open_files = (256, hard)

        with Albedo(prepare=prepare) as app:
            headers = {"Authorization": "Bearer " + app.connection["token"]}
            connections = []
            for _ in range(CONNECTIONS):
                connection = http.client.HTTPConnection(
                    "127.0.0.1", app.connection["port"], timeout=20
                )
                connection.connect()
                self.addCleanup(connection.close)
                connections.append(connection)
            for connection in connections:
                connection.request("GET", "/server", headers=headers)
                response = connection.getresponse()
                response.read()
                self.assertEqual(response.status, 200)

    # exclusive: holds the daemon's store locked while it shuts down
    @exclusive
    def test_a_shutdown_stopped_by_a_stalled_step_still_ends_by_its_deadline(self):
        # A drain step that cannot finish (here a session that cannot reach the
        # store) once left the daemon serving forever: the stop request's
        # timeout was checked and then never used.
        # A cell leaves the session a kernel whose namespace closing saves.
        provider = Provider(
            lambda request: (
                python("answer = 7")
                if request["messages"][-1].get("role") == "user"
                else text("ok")
            )
        )
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "hello").close()
            app.idle(session)
            with app.api("/server") as response:
                instance = json.load(response)["instance_id"]
            pid = app.connection["pid"]
            store = sqlite3.connect(
                app.home / "albedo.sqlite", timeout=0, isolation_level=None
            )
            self.addCleanup(store.close)
            store.execute("BEGIN EXCLUSIVE")
            began = time.monotonic()
            app.api(
                "/server/shutdown", {"instance_id": instance, "timeout_ms": 2000}
            ).close()
            while alive(pid) and time.monotonic() - began < 20:
                time.sleep(0.05)
            self.assertFalse(alive(pid), "the daemon outlived its shutdown deadline")
            store.execute("ROLLBACK")
            self.assertIn(
                "shutdown: still closing 1 session at the 2000 ms deadline",
                (app.home / "daemon.log").read_text(),
            )

    def test_a_connection_that_never_sends_a_request_is_closed(self):
        # Otherwise it holds a descriptor until the client goes, and a daemon
        # out of files cannot get back the ones idle clients took.
        with Albedo() as app:
            began = time.monotonic()
            with socket.create_connection(
                ("127.0.0.1", app.connection["port"]), timeout=30
            ) as connection:
                self.assertEqual(connection.recv(1), b"")
            self.assertLess(time.monotonic() - began, 20)

    # exclusive: changes daemon open-file limits and crashes its listener
    @exclusive
    def test_a_listener_out_of_files_comes_back_on_the_daemons_port(self):
        # Accepts past the open-file limit crash glisten's acceptors until mist
        # restarts the whole listener, on the port it was built with. A port
        # the OS picks at each start would bring it back somewhere daemon.json
        # does not say, leaving a live daemon no client can reach.
        def prepare(app):
            app.daemon.open_files = (128, 128)

        with Albedo(prepare=prepare) as app:
            pid, port = app.connection["pid"], app.connection["port"]
            flood = []
            for _ in range(CONNECTIONS):
                try:
                    flood.append(
                        socket.create_connection(("127.0.0.1", port), timeout=20)
                    )
                except OSError:
                    pass
            # Nothing the daemon sends ends these sockets: each one ends when
            # the restarted listener's tree drops the connection it accepted,
            # or resets the one still waiting in its old socket's backlog.
            for connection in flood:
                try:
                    self.assertEqual(connection.recv(1), b"")
                except ConnectionResetError:
                    pass
                connection.close()

            record = json.loads((app.home / "daemon.json").read_text())
            self.assertEqual((record["pid"], record["port"]), (pid, port))
            deadline = time.monotonic() + 20
            while True:
                try:
                    with app.api("/server") as response:
                        self.assertEqual(response.status, 200)
                    break
                except OSError:
                    self.assertLess(
                        time.monotonic(), deadline, "the daemon's port stayed closed"
                    )
                    time.sleep(0.1)

    # exclusive: enables daemon inspection and kills the listener's supervisor
    @exclusive
    def test_the_daemon_outlives_its_listener_supervisor(self):
        # A listener tree that gives up (every acceptor crashing under a flood,
        # say) must not take the daemon with it: the keeper brings the listener
        # back on the same port while sessions and kernels carry on.
        with Albedo(
            prepare=lambda app: app.daemon.env.update(ALBEDO_INSPECT="1")
        ) as app:
            pid, port = app.connection["pid"], app.connection["port"]
            killed = kill_listener_supervisor(app, port)
            self.assertTrue(killed.startswith("<"), killed)
            deadline = time.monotonic() + 15
            while True:
                try:
                    with app.api("/server") as response:
                        self.assertEqual(response.status, 200)
                    break
                except OSError:
                    self.assertLess(
                        time.monotonic(), deadline, "the daemon's port stayed closed"
                    )
                    time.sleep(0.1)
            record = json.loads((app.home / "daemon.json").read_text())
            self.assertEqual((record["pid"], record["port"]), (pid, port))

    # exclusive: runs the daemon on a private Erlang install and deletes it
    @exclusive
    def test_a_daemon_whose_erlang_install_is_deleted_keeps_publishing_settings(
        self,
    ):
        # A package upgrade deletes the install a long-running daemon started
        # from, and Erlang loads modules on first call: the first settings save
        # afterwards (the TUI's /v) needed one nothing had loaded, failed with
        # undef halfway through its publication, and left every settings read
        # failing until a restart.
        root = Path(
            subprocess.run(
                ["erl", "-noshell", "-eval", "io:put_chars(code:root_dir()), halt()."],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
        )

        def prepare(app):
            install = app.root / "erlang"
            shutil.copytree(root, install, symlinks=True)
            # A copy of the nix store keeps its read-only directories.
            for directory, _, _ in os.walk(install):
                os.chmod(directory, 0o755)
            # erl finds its root from its own path, but nix's erl is a wrapper
            # that runs the original by absolute path; ERL_ROOTDIR wins in both.
            # This scenario verifies the real upgrade protection, not the test
            # daemon's normal fast boot mode.
            app.daemon.env.pop("ALBEDO_PRELOAD", None)
            app.daemon.env.update(
                ALBEDO_INSPECT="1",
                ERL_ROOTDIR=str(install),
                PATH=f"{install / 'bin'}{os.pathsep}{app.daemon.env['PATH']}",
            )

        with Albedo(prepare=prepare) as app:
            inspection = Inspection(app)
            deadline = time.monotonic() + 60
            while (
                outcome := inspection.evaluate(
                    'io:format("~p", [Call(persistent_term, get, '
                    "[{albedo_code, preloaded}, pending])])"
                )
            ) == "pending":
                self.assertLess(time.monotonic(), deadline, "preload never finished")
                time.sleep(0.2)
            self.assertTrue(outcome.startswith("{ok,"), outcome)
            install = app.root / "erlang"
            self.assertEqual(
                inspection.evaluate("io:put_chars(Call(code, root_dir, []))"),
                str(install),
            )
            shutil.rmtree(install)
            # An unused OTP module stays unloaded, but its boot-time beam is
            # still available after the install disappears.
            self.assertEqual(
                inspection.evaluate(
                    'io:format("~p", [Call(code, is_loaded, [snmp_pdus])])'
                ),
                "false",
            )
            self.assertEqual(
                inspection.evaluate(
                    'io:format("~p", [Call(code, ensure_loaded, [snmp_pdus])])'
                ),
                "{module,snmp_pdus}",
            )

            route = "/settings/ui"
            with app.api(route) as response:
                tools = json.load(response)["tools"]
                etag = response.headers["ETag"]
            with app.api(
                route, {"tools": not tools}, method="PATCH", headers={"If-Match": etag}
            ) as response:
                self.assertEqual(
                    json.load(response)["resource"]["value"]["tools"], not tools
                )
            self.assertFalse((app.home / ".settings-recovery").exists())
            with app.api("/server") as response:
                notices = json.load(response)["notices"]
            self.assertIn(
                "warning",
                [n["kind"] for n in notices if n["id"].startswith("runtime-removed-")],
            )

    @exclusive
    def test_the_boot_warm_manifest_names_only_modules_that_exist(self):
        def prepare(app):
            app.env.update(ALBEDO_INSPECT="1")

        recorded = (
            (Path(__file__).resolve().parents[1] / "apps/albedo/priv/boot-modules.txt")
            .read_text()
            .splitlines()
        )
        with Albedo(prepare=prepare) as app:
            unknown = json.loads(
                Inspection(app).evaluate(
                    "io:put_chars(json:encode([atom_to_binary(M) || M <- "
                    + json.dumps(recorded).replace('"', "'")
                    + ", Call(code, which, [M]) =:= non_existing]))"
                )
            )
            self.assertEqual(unknown, [], "priv/boot-modules.txt names missing modules")

    @exclusive
    def test_an_ordinary_text_turn_leaves_the_acp_modules_unloaded(self):
        def prepare(app):
            app.env.update(ALBEDO_INSPECT="1")

        modules = "['albedo@acp@acp_session', 'albedo@http@http_acp']"
        with Albedo(prepare=prepare) as app:
            inspection = Inspection(app)
            unknown = json.loads(
                inspection.evaluate(
                    "io:put_chars(json:encode([atom_to_binary(M) || M <- "
                    + modules
                    + ", Call(code, which, [M]) =:= non_existing]))"
                )
            )
            self.assertEqual(
                unknown, [], "ACP module names must refer to existing modules"
            )
            session = app.session()
            app.prompt(session, "hello").close()
            app.idle(session)
            loaded = json.loads(
                inspection.evaluate(
                    "io:put_chars(json:encode([atom_to_binary(M) || M <- "
                    + modules
                    + ", Call(code, is_loaded, [M]) =/= false]))"
                )
            )
            self.assertEqual(
                loaded, [], "ordinary text turns must not load the ACP stack"
            )

    @exclusive
    def test_lazy_code_uses_the_boot_copy_after_a_build_overwrites_its_beam(self):
        def compile_probe(app, value):
            source = app.root / "albedo_lazy_probe.erl"
            source.write_text(
                f"-module(albedo_lazy_probe). -export([value/0]). value() -> {value}.\n"
            )
            compiled = app.root / "compiled"
            compiled.mkdir(exist_ok=True)
            subprocess.run(["erlc", "-o", str(compiled), str(source)], check=True)
            # Gleam 1.19 writes its compiled ETF forms to this same inode.
            (app.root / "probe/ebin/albedo_lazy_probe.beam").write_bytes(
                (compiled / "albedo_lazy_probe.beam").read_bytes()
            )

        def prepare(app):
            ebin = app.root / "probe/ebin"
            ebin.mkdir(parents=True)
            (ebin / "probe.app").write_text(
                '{application, probe, [{vsn, "1"}, {modules, [albedo_lazy_probe]}]}.\n'
            )
            compile_probe(app, "before")
            app.daemon.env.pop("ALBEDO_PRELOAD", None)
            app.env.update(ALBEDO_INSPECT="1")
            app.env["ERL_FLAGS"] += f" -pa {ebin}"

        with Albedo(prepare=prepare) as app:
            inspection = Inspection(app)
            self.assertEqual(
                inspection.evaluate(
                    'io:format("~p", [Call(code, is_loaded, [albedo_lazy_probe])])'
                ),
                "false",
            )
            compile_probe(app, "updated")
            self.assertEqual(
                inspection.evaluate(
                    'io:format("~p", [Call(albedo_lazy_probe, value, [])])'
                ),
                "before",
            )
            self.assertTrue((app.home / "code-cache").is_dir())
            app.daemon.shutdown()
            self.assertFalse((app.home / "code-cache").exists())

    @exclusive
    def test_a_sealed_build_boots_from_its_extension_cache_through_the_code_snapshot(
        self,
    ):
        # The daemon copies its mutable applications into code-cache before it
        # reads its extension declarations, so the copy must carry the sealed
        # cache and its key, or a sealed build that is not a pinned Nix store
        # path constructs every declaration again. A description marked inside
        # the cache shows which one the daemon installed.
        mark = "declared by the sealed extension cache"

        def prepare(app):
            source = Path(app.env["ALBEDO_DAEMON"]).parent
            build = app.root / "sealed"
            build.mkdir()
            for package in source.iterdir():
                if package.is_dir() and package.name != "albedo":
                    (build / package.name).symlink_to(package.resolve())
            albedo = build / "albedo"
            albedo.mkdir()
            for entry in ("ebin", "priv"):
                (albedo / entry).symlink_to((source / "albedo" / entry).resolve())
            for sidecar in (".build-digest-v2", ".extensions-key"):
                shutil.copy(source / "albedo" / sidecar, albedo / sidecar)
            subprocess.run(
                [
                    "erl",
                    "-noshell",
                    "-eval",
                    f"{{ok, Bytes}} = file:read_file({json.dumps(str(source / 'albedo' / '.extensions.etf'))}),"
                    " {Key, {config, Extensions, Defaults}} = binary_to_term(Bytes),"
                    ' Marked = [case element(2, E) of <<"view">> ->'
                    f" setelement(3, E, <<{json.dumps(mark)}>>); _ -> E end || E <- Extensions],"
                    f" ok = file:write_file({json.dumps(str(albedo / '.extensions.etf'))},"
                    " term_to_binary({Key, {config, Marked, Defaults}})), halt().",
                ],
                check=True,
            )
            launcher = build / "albedo-daemon"
            launcher.write_text(
                "#!/bin/sh\n"
                f"exec {harness.ROOT}/apps/albedo/priv/bin/albedo-daemon erl -pa {build}/*/ebin "
                "-eval 'albedo@@main:run(albedo)' -noshell -extra \"$@\"\n"
            )
            launcher.chmod(0o755)
            # A standby of the gate's build shares this digest but not this copy.
            app.env.update(ALBEDO_DAEMON=str(launcher), ALBEDO_STANDBY="0")
            app.daemon.env.pop("ALBEDO_PRELOAD", None)

        with Albedo(prepare=prepare) as app:
            with app.api("/server?include=extensions") as response:
                inventory = json.load(response)["extension_inventory"]
            self.assertEqual(
                [item["description"] for item in inventory if item["id"] == "view"],
                [mark],
            )
            self.assertTrue(
                (app.home / "code-cache" / "albedo" / ".extensions-key").exists()
            )

    def test_a_thoughts_duration_is_kept_with_the_transcript(self):
        # summarized thinking streams once it is written: here the response
        # opens, thinks 0.6s, and its summary comes 0.3s before the answer,
        # so the thought is timed from the opening, not the summary
        def chunk(delta, finish=None):
            return {
                "id": "fixture",
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
            }

        reply = Reply(
            "text",
            delay=0.3,
            events=[
                chunk({"role": "assistant"}),
                chunk({"reasoning_content": "weighing it"}),
                chunk({"content": "answer"}),
                chunk({}, "stop"),
            ],
        )
        provider = Provider(lambda _request: reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            before = app.stream_page(session)
            app.prompt(session, "think first").close()
            app.idle(session)

            replay = app.stream_page(session, before)
            thoughts = [
                event["data"]
                for event in replay["events"]
                if event["type"] == "thinking"
            ]
            self.assertEqual(
                "".join(thought["text"] for thought in thoughts), "weighing it"
            )
            [published] = [
                event["data"]["entry"]
                for event in replay["events"]
                if event["type"] == "message"
                and event["data"]["entry"]["kind"] == "thinking"
            ]
            self.assertGreaterEqual(published["thinking_duration_ms"], 500)
            [durable] = [
                entry
                for entry in app.history(session)["items"]
                if entry["kind"] == "thinking"
            ]
            self.assertEqual(
                "".join(
                    part["text"]
                    for part in durable["content"]
                    if part["kind"] == "text"
                ),
                "weighing it",
            )
            self.assertGreaterEqual(durable["thinking_duration_ms"], 500)
            self.assertEqual(published["id"], durable["id"])

    def test_chunked_input_admission_counts_decoded_body_and_keeps_connection(self):
        provider = Provider(lambda _: text("chunked answer"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            input_id = operation_id()
            intent = {"kind": "message", "text": "chunked Café 😀"}
            payload = json.dumps(intent, ensure_ascii=False).encode()
            chunks = [payload[index : index + 3] for index in range(0, len(payload), 3)]
            connection = http.client.HTTPConnection(
                "127.0.0.1", app.connection["port"], timeout=20
            )
            self.addCleanup(connection.close)
            headers = {
                "Authorization": "Bearer " + app.connection["token"],
                "Content-Type": "application/json",
            }
            connection.request(
                "PUT",
                f"/sessions/{session}/inputs/{input_id}",
                chunks,
                headers,
                encode_chunked=True,
            )
            response = connection.getresponse()
            self.assertEqual(response.status, 202)
            self.assertEqual(json.load(response)["id"], input_id)
            connection.request("GET", "/server", headers=headers)
            response = connection.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(json.load(response)["state"], "ready")
            app.idle(session)
            users = [
                entry
                for entry in app.history(session)["items"]
                if entry["kind"] == "user"
            ]
            self.assertEqual([entry["input_id"] for entry in users], [input_id])
            self.assertEqual(
                [
                    part["text"]
                    for entry in users
                    for part in entry["content"]
                    if part["kind"] == "text"
                ],
                [intent["text"]],
            )
            self.assertEqual(len(provider.requests), 1)
