"""One WebSocket must isolate subscriptions and preserve the SSE replay cursor."""

from collections.abc import Mapping
import base64
import hashlib
import http.client
import json
import os
import secrets
import socket
import struct
import time
import unittest
import urllib.error
import urllib.parse

from harness import Albedo, Provider, exclusive, operation_id, text


class WebSocket:
    """A masked stdlib client for the daemon's JSON event socket."""

    def __init__(self, app):
        address = urllib.parse.urlsplit(app.base)
        self.socket = socket.create_connection((address.hostname, address.port), 20)
        self.reader = self.socket.makefile("rb")
        key = base64.b64encode(secrets.token_bytes(16)).decode()
        self.socket.sendall(
            (
                f"GET /events HTTP/1.1\r\nHost: {address.netloc}\r\n"
                "Connection: Upgrade\r\nUpgrade: websocket\r\n"
                f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                f"Authorization: Bearer {app.connection['token']}\r\n\r\n"
            ).encode()
        )
        try:
            status = self.reader.readline()
            if b" 101 " not in status:
                raise AssertionError(f"WebSocket upgrade failed: {status!r}")
            headers = {}
            while (line := self.reader.readline()) not in (b"\r\n", b""):
                name, value = line.decode().split(":", 1)
                headers[name.lower()] = value.strip()
            expected = base64.b64encode(
                hashlib.sha1(
                    (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()
                ).digest()
            ).decode()
            if headers.get("sec-websocket-accept") != expected:
                raise AssertionError(f"bad WebSocket accept: {headers}")
        except BaseException:
            self.close()
            raise

    def close(self):
        self.reader.close()
        self.socket.close()

    def frame(self, opcode, payload):
        mask = secrets.token_bytes(4)
        size = len(payload)
        header = bytes([0x80 | opcode])
        if size < 126:
            header += bytes([0x80 | size])
        elif size < 65536:
            header += bytes([0x80 | 126]) + struct.pack("!H", size)
        else:
            header += bytes([0x80 | 127]) + struct.pack("!Q", size)
        self.socket.sendall(
            header
            + mask
            + bytes(value ^ mask[i % 4] for i, value in enumerate(payload))
        )

    def send(self, **message):
        self.frame(1, json.dumps(message).encode())

    def read_exact(self, size):
        value = self.reader.read(size)
        if len(value) != size:
            raise AssertionError("WebSocket closed before a complete frame")
        return value

    def receive(self):
        message = bytearray()
        while True:
            flags, length = self.read_exact(2)
            opcode = flags & 15
            if length & 128:
                raise AssertionError("server sent a masked frame")
            if length == 126:
                length = struct.unpack("!H", self.read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self.read_exact(8))[0]
            if length > 1048576:
                raise AssertionError("event frame exceeded 1 MiB")
            payload = self.read_exact(length)
            if opcode == 8:
                raise AssertionError(f"WebSocket closed: {payload!r}")
            if opcode == 9:
                self.frame(10, payload)
                continue
            if opcode == 10:
                continue
            if opcode not in (0, 1):
                raise AssertionError(f"unexpected opcode {opcode}")
            message.extend(payload)
            if len(message) > 1048576:
                raise AssertionError("event message exceeded 1 MiB")
            if flags & 128:
                return json.loads(message)


def user_texts(batch):
    return [
        part["text"]
        for event in batch["events"]
        if event["type"] == "message" and event["data"]["entry"]["kind"] == "user"
        for part in event["data"]["entry"]["content"]
        if part["kind"] == "text"
    ]


class EventsTest(unittest.TestCase):
    def setUp(self):
        self.provider = Provider(lambda _: text("socket answer"))
        self.addCleanup(self.provider.close)

    def connect(self, app):
        connection = WebSocket(app)
        self.addCleanup(connection.close)
        return connection

    def until(self, connection, predicate, *, reject=()):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            reply = connection.receive()
            self.assertNotIn("failure", reply, reply)
            self.assertNotIn(reply.get("key"), reject, reply)
            if predicate(reply):
                return reply
        self.fail("event socket did not deliver the expected reply")

    def test_multiplexes_sessions_and_list_and_ends_only_the_deleted_subscription(self):
        with Albedo(self.provider) as app:
            sessions = {"left": app.session(), "right": app.session()}
            connection = self.connect(app)
            for key, session in sessions.items():
                connection.send(key=key, type="session", session_id=session, tail=0)
            connection.send(key="roots", type="sessions", scope="roots")
            initial = {}
            while len(initial) < 3:
                reply = connection.receive()
                self.assertNotIn("failure", reply, reply)
                initial[reply["key"]] = reply["batch"]
            for key, session in sessions.items():
                self.assertEqual(initial[key]["snapshot"]["id"], session)
            self.assertEqual(
                [event["type"] for event in initial["roots"]["events"]],
                ["ready", "reset"],
            )

            for key, session in sessions.items():
                app.prompt(session, f"question for {key}").close()
            observed = {key: [] for key in sessions}
            completed = set()
            listed = set()

            def both_completed(reply):
                key = reply["key"]
                if key in sessions:
                    batch = reply["batch"]
                    observed[key].extend(user_texts(batch))
                    if any(e["type"] == "turn_completed" for e in batch["events"]):
                        completed.add(key)
                elif key == "roots":
                    for event in reply["batch"]["events"]:
                        if event["type"] == "activity":
                            listed.add(event["data"]["session_id"])
                        elif event["type"] == "invalidate":
                            listed.update(event["data"]["session_ids"])
                return len(completed) == 2 and listed.issuperset(sessions.values())

            self.until(connection, both_completed)
            self.assertEqual(
                observed, {key: [f"question for {key}"] for key in sessions}
            )
            for session in sessions.values():
                app.idle(session)

            connection.send(key="left", type="stop")
            self.until(connection, lambda reply: reply == {"key": "left", "end": True})
            app.prompt(sessions["left"], "must not reach stopped subscription").close()
            app.idle(sessions["left"])
            app.prompt(sessions["right"], "right remains subscribed").close()
            self.until(
                connection,
                lambda reply: (
                    reply.get("key") == "right"
                    and "right remains subscribed" in user_texts(reply["batch"])
                ),
                reject=("left",),
            )
            app.idle(sessions["right"])
            resource = f"/sessions/{sessions['right']}/configuration"
            with app.api(resource) as response:
                validator = response.getheader("ETag")
                response.read()
            app.api(
                resource.removesuffix("/configuration"),
                method="DELETE",
                headers={"If-Match": validator},
            ).close()
            self.until(
                connection,
                lambda reply: reply == {"key": "right", "end": True},
                reject=("left",),
            )
            connection.send(type="ping")
            self.until(
                connection,
                lambda reply: reply == {"type": "pong"},
                reject=("left", "right"),
            )

    def test_list_of_every_session_includes_child_sessions(self):
        with Albedo(self.provider) as app:
            parent = app.session()
            # The child exists before either list follows, so what announces
            # its creation cannot tell the two scopes apart.
            child = operation_id()
            app.api(
                f"/sessions/{child}",
                {
                    "kind": "child",
                    "parent_id": parent,
                    "address": "listed-child",
                    "name": "listed-child",
                    "initial_input_id": operation_id(),
                    "task": "say hello",
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            ).close()
            app.idle(child)

            connection = self.connect(app)
            # The frames the web client's session list sends
            # (web/src/lib/stream.ts). The roots list is the control.
            for key, scope in (("all", "all"), ("roots", "roots")):
                connection.send(key=key, type="sessions", scope=scope)
                first = self.until(connection, lambda reply: reply.get("key") == key)
                self.assertEqual(
                    [event["type"] for event in first["batch"]["events"]],
                    ["ready", "reset"],
                )
            connection.send(key="unknown", type="sessions", scope="everything")
            # The list follows may deliver more batches before the refusal.
            refused = connection.receive()
            while refused.get("key") in ("all", "roots") and "failure" not in refused:
                refused = connection.receive()
            self.assertEqual(refused["key"], "unknown")
            self.assertEqual(refused["failure"]["code"], "invalid_request")

            # The child works after both lists follow, and only the list of
            # every session shows it.
            seen = {"all": set(), "roots": set()}
            parent_sequence = {"roots": 0}

            def record(reply):
                if reply.get("key") not in seen:
                    return
                for event in reply["batch"]["events"]:
                    if event["type"] != "activity":
                        continue
                    session = event["data"]["session_id"]
                    seen[reply["key"]].add(session)
                    if session == parent and reply["key"] == "roots":
                        parent_sequence["roots"] = max(
                            parent_sequence["roots"],
                            event["data"]["cursor"]["sequence"],
                        )

            app.prompt(child, "again").close()
            self.until(connection, lambda reply: record(reply) or child in seen["all"])
            # Then the parent works. The roots list receives its events in the
            # order they were published, so once it shows parent work that
            # started after the child's, it has had its chance to show the
            # child.
            started = app.idle(parent)["cursor"]["sequence"]
            app.prompt(parent, "after the child").close()
            self.until(
                connection,
                lambda reply: record(reply) or parent_sequence["roots"] > started,
            )
            self.assertNotIn(child, seen["roots"])

    def test_resume_uses_the_same_cursor_without_reset_or_duplicate_messages(self):
        with Albedo(self.provider) as app:
            session = app.session()
            app.prompt(session, "already consumed").close()
            app.idle(session)
            connection = self.connect(app)
            connection.send(key="before", type="session", session_id=session, tail=0)
            before = self.until(connection, lambda reply: reply.get("key") == "before")[
                "batch"
            ]
            connection.close()

            app.prompt(session, "while disconnected").close()
            app.idle(session)
            resumed = self.connect(app)
            resumed.send(
                key="after",
                type="session",
                session_id=session,
                tail=0,
                after_generation=before["generation"],
                after_seq=before["cursor"],
            )
            consumed = before["cursor"]
            observed = []

            def completed(reply):
                nonlocal consumed
                self.assertEqual(reply["key"], "after")
                batch = reply["batch"]
                self.assertEqual(batch["generation"], before["generation"])
                self.assertNotIn("reset", [event["type"] for event in batch["events"]])
                sequences = [event["sequence"] for event in batch["events"]]
                self.assertEqual(
                    sequences, list(range(consumed + 1, consumed + 1 + len(sequences)))
                )
                self.assertEqual(
                    batch["cursor"], sequences[-1] if sequences else consumed
                )
                consumed = batch["cursor"]
                observed.extend(user_texts(batch))
                return any(
                    event["type"] == "turn_completed" for event in batch["events"]
                )

            self.until(resumed, completed)
            self.assertEqual(observed, ["while disconnected"])

    def test_subscription_limits_and_cursor_failures_leave_other_keys_live(self):
        with Albedo(self.provider) as app:
            session = app.session()
            connection = self.connect(app)
            connection.send(key="keep", type="session", session_id=session, tail=0)
            self.until(connection, lambda reply: reply.get("key") == "keep")
            connection.send(
                key="bad-cursor",
                type="session",
                session_id=session,
                tail=0,
                after_generation="invalid",
                after_seq=0,
            )
            failure = connection.receive()
            self.assertEqual(failure["key"], "bad-cursor")
            self.assertIn("failure", failure)
            self.assertNotIn("batch", failure)
            for payload, key in [
                (b"{", ""),
                (b'{"key":"unknown","type":"unknown"}', "unknown"),
                (b'{"key":"duplicate","type":"ping","type":"ping"}', "duplicate"),
                (b'{"key":"extra","type":"stop","extra":true}', "extra"),
            ]:
                with self.subTest(command=payload):
                    connection.frame(1, payload)
                    failure = connection.receive()
                    self.assertEqual(failure["key"], key)
                    self.assertEqual(failure["failure"]["code"], "invalid_request")
                    self.assertNotIn("batch", failure)

            # Every key follows the same session: removing one must not unwatch another.
            others = {f"copy-{index}" for index in range(63)}
            for key in sorted(others):
                connection.send(key=key, type="session", session_id=session, tail=0)
            ready = set()

            def all_ready(reply):
                self.assertIn(reply["key"], others)
                self.assertEqual(reply["batch"]["snapshot"]["id"], session)
                ready.add(reply["key"])
                return ready == others

            self.until(connection, all_ready)
            connection.send(
                key="over-limit", type="session", session_id=session, tail=0
            )
            failure = connection.receive()
            self.assertEqual(failure["key"], "over-limit")
            self.assertEqual(failure["failure"]["code"], "follow_limit")
            self.assertNotIn("batch", failure)

            for key in sorted(others):
                connection.send(key=key, type="stop")
            stopped = set()

            def all_stopped(reply):
                self.assertEqual(reply, {"key": reply["key"], "end": True})
                self.assertIn(reply["key"], others)
                stopped.add(reply["key"])
                return stopped == others

            self.until(connection, all_stopped)
            connection.send(
                key="replacement", type="session", session_id=session, tail=0
            )
            self.until(
                connection,
                lambda reply: reply.get("key") == "replacement",
                reject=others,
            )
            app.prompt(session, "survives per-key failures and unsubscribe").close()
            observed = set()

            def both_live(reply):
                self.assertIn(reply["key"], {"keep", "replacement"})
                if "survives per-key failures and unsubscribe" in user_texts(
                    reply["batch"]
                ):
                    observed.add(reply["key"])
                return observed == {"keep", "replacement"}

            self.until(connection, both_live, reject=others)
            app.idle(session)

    def test_upgrade_requires_authentication_allowed_origin_and_websocket_headers(self):
        with Albedo(self.provider) as app:
            address = urllib.parse.urlsplit(app.base)
            token = {"Authorization": "Bearer " + app.connection["token"]}
            upgrade = {
                "Connection": "Upgrade",
                "Upgrade": "websocket",
                "Sec-WebSocket-Key": base64.b64encode(secrets.token_bytes(16)).decode(),
                "Sec-WebSocket-Version": "13",
            }
            for name, headers, status in [
                ("missing token", upgrade, 401),
                (
                    "forbidden origin",
                    {**upgrade, **token, "Origin": "https://evil.example"},
                    403,
                ),
                ("missing upgrade", token, 400),
            ]:
                with self.subTest(boundary=name):
                    connection = http.client.HTTPConnection(
                        address.hostname, address.port, timeout=20
                    )
                    try:
                        connection.request("GET", "/events", headers=headers)
                        response = connection.getresponse()
                        self.assertEqual(response.status, status)
                        response.read()
                    finally:
                        connection.close()

    def test_paired_admission_checks_companion_credentials_and_callbacks(
        self,
    ) -> None:
        with Albedo(self.provider) as app:
            # The harness supplies the ordinary daemon bearer for each request.
            peer = {"X-Albedo-Iroh-Signer": "a" * 64}
            websocket_peer = peer | {
                "Connection": "Upgrade",
                "Upgrade": "websocket",
                "Sec-WebSocket-Key": base64.b64encode(secrets.token_bytes(16)).decode(),
                "Sec-WebSocket-Version": "13",
            }
            authenticate = (401, "authentication_required")
            forbidden = (403, "iroh_browser_forbidden")
            for method, path, headers, expected in [
                ("GET", "/hosts", peer, authenticate),
                ("GET", "/events", websocket_peer, authenticate),
                ("PATCH", "/settings/ui", peer, authenticate),
                ("GET", "/server/iroh/browsers", peer, authenticate),
                ("POST", "/server/iroh/ready", peer, forbidden),
                ("POST", "/server/iroh/redeem", peer, forbidden),
                ("GET", "/server/iroh/browsers/" + "a" * 64, peer, forbidden),
                ("POST", "/server/iroh/ready", {}, authenticate),
            ]:
                with self.subTest(method=method, path=path, headers=headers.keys()):
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        app.api(path, method=method, headers=headers).close()
                    with caught.exception as response:
                        self.assertEqual(
                            (response.code, json.load(response)["code"]), expected
                        )

    # The addresses belong to the daemon the class shares, and the test
    # restarts it to read them back.
    @exclusive
    def test_pairing_addresses_are_saved_validated_and_reset(self) -> None:
        with Albedo(self.provider) as app:

            def read() -> tuple[dict[str, str], str]:
                with app.api("/server/iroh/browsers") as response:
                    listing = json.load(response)
                    etag = response.headers["ETag"]
                return {key: listing[key] for key in ("web_url", "relay")}, etag

            def addresses() -> dict[str, str]:
                return read()[0]

            def measures() -> bool:
                with app.api("/server/iroh/browsers") as response:
                    return json.load(response)["measures_relay"]

            def change(
                fields: Mapping[str, str | None], etag: str | None = None
            ) -> dict[str, str]:
                observed = read()[1] if etag is None else etag
                with app.api(
                    "/server/iroh",
                    fields,
                    method="PATCH",
                    headers={"If-Match": observed} if observed else {},
                ) as response:
                    changed = json.load(response)
                    return {key: changed[key] for key in ("web_url", "relay")}

            # A change must name the addresses it was made from.
            stale = read()[1]
            for etag, status in [("", 428), ('"not-current"', 412)]:
                with self.subTest(etag=etag):
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        change({"web_url": "https://example.org"}, etag)
                    with caught.exception as response:
                        self.assertEqual(response.code, status)

            defaults = addresses()
            self.assertEqual(defaults["web_url"], "https://app.albedo.sh")
            # Nothing chose a relay yet, so the first invitation measures.
            self.assertTrue(measures())
            chosen = {
                "web_url": "http://localhost:8080/albedo",
                "relay": "https://relay.example.org/",
            }
            self.assertEqual(
                change(chosen | {"relay": "https://relay.example.org"}), chosen
            )
            self.assertEqual(addresses(), chosen)
            self.assertFalse(measures())
            # The daemon saved them: a restart reads back the same addresses
            # under the same validator.
            saved = read()
            app.restart()
            self.assertEqual(read(), saved)
            self.assertEqual(saved[0], chosen)
            for fields in [
                {"web_url": "http://example.org"},
                {"web_url": "https://user@example.org"},
                {"relay": "http://relay.example.org"},
                {"relay": "https://relay.example.org/path"},
                {"relay": "https://relay.example.org:99999"},
                {"relay": "https://relay example.org"},
                {"relay": "https://10.0.0.256"},
                {"relay": "https://relay.1"},
                {"web_url": "https://example.org:99999"},
                {"web_url": "https://exa mple.org"},
            ]:
                with self.subTest(fields=fields):
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        change(fields)
                    with caught.exception as response:
                        self.assertEqual(
                            (response.code, json.load(response)["code"]),
                            (400, "invalid_request"),
                        )
            # A host only the pairing helper's parser refuses is not saved.
            with self.assertRaises(urllib.error.HTTPError) as caught:
                change({"relay": "https://xn--0.example/"})
            with caught.exception as response:
                self.assertEqual(
                    (response.code, json.load(response)["code"]),
                    (400, "iroh_relay_refused"),
                )
            # An address a companion can use is still accepted.
            self.assertEqual(
                change({"relay": "https://10.0.0.1:8443"})["relay"],
                "https://10.0.0.1:8443/",
            )
            change({"relay": chosen["relay"]})
            self.assertEqual(addresses(), chosen)
            self.assertEqual(
                change({"web_url": None}), chosen | {"web_url": defaults["web_url"]}
            )
            # The validator from before the first change no longer applies.
            with self.assertRaises(urllib.error.HTTPError) as caught:
                change({"web_url": "https://example.org"}, stale)
            with caught.exception as response:
                self.assertEqual(response.code, 412)
            # With no ALBEDO_IROH_RELAY, a reset has no fixed target: it
            # measures the public relays again and saves the closest. A
            # stand-in answers the helper's measurement, so the test reaches
            # no network, and passes everything else to the real helper.
            with app.api("/server/iroh/browsers") as response:
                self.assertNotIn("default_relay", json.load(response))
            nearest = "https://euc1-1.relay.n0.iroh.link/"
            helper = os.environ["ALBEDO_IROH_BIN"]

            def measuring(app: Albedo) -> None:
                stand_in = app.root / "albedo-iroh-nearest"
                stand_in.write_text(
                    "#!/bin/sh\n"
                    f'[ "$1" = nearest ] && {{ echo {nearest}; exit 0; }}\n'
                    f'exec "{helper}" "$@"\n'
                )
                stand_in.chmod(0o755)
                app.env["ALBEDO_IROH_BIN"] = str(stand_in)

            app.restart(prepare=measuring)
            self.assertEqual(change({"relay": None}), defaults | {"relay": nearest})
            with app.api("/server/iroh/browsers") as response:
                listing = json.load(response)
            self.assertEqual(
                (listing["relay"], listing["relay_source"], listing["measures_relay"]),
                (nearest, "automatic", False),
            )
