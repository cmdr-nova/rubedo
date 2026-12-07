"""Colab protocol tests: local refusals and interrupted downloads need no live GPU.

The daemon cannot deterministically reproduce an occupied Colab ssh slot or a
proxy that ignores Range; these tests exercise those responses locally.
"""

import asyncio
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from collections.abc import Generator
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Never
from unittest.mock import AsyncMock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))

import albedo_ssh  # noqa: E402
import scratch  # noqa: E402
from albedo_api import PythonApi  # noqa: E402
from albedo_capture import Capture  # noqa: E402
from albedo_plugins import colab  # noqa: E402

scratch.claim("harness")

REAL_ACCOUNT = colab._account
ACCOUNT = {"access": "test-token", "email": "user@example.com"}


def instance(**fields: Any) -> colab.ColabInstance:
    return colab.ColabInstance(
        {
            "id": "gpu-t4-1",
            "endpoint": "gpu-t4-1",
            "name": "dev-t4",
            "variant": "GPU",
            "accelerator": "T4",
            "shape": "standard",
            "status": "active",
            "url": None,
            "token": None,
            "token_expires_in": None,
            "raw": {},
            **fields,
        }
    )


@contextmanager
def runtime_proxy(
    status: int, body: bytes, headers: dict[str, str] | None = None
) -> Generator[tuple[str, list[tuple[str, Any]]]]:
    requests = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            requests.append((self.path, self.headers))
            self.send_response(status)
            for key, value in (headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True
    )
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_port}", requests
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


class ColabPluginTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.home = tempfile.mkdtemp(prefix="albedo-colab-home-")
        (Path(self.home) / ".ssh").mkdir()
        env = patch.dict(os.environ, {"HOME": self.home})
        env.start()
        self.addCleanup(env.stop)
        account = patch.object(colab, "_account", AsyncMock(return_value=ACCOUNT))
        account.start()
        self.addCleanup(account.stop)
        route = patch.object(colab, "_route", AsyncMock(return_value=None))
        route.start()
        self.addCleanup(route.stop)
        self.addCleanup(albedo_ssh.ALIASES.clear)

    async def test_account_comes_from_the_daemon_and_its_refusal_is_a_colab_error(
        self,
    ) -> None:
        class Refused(Exception):
            pass

        calls = []

        async def host(method: str, args: Any) -> Never:
            calls.append(method)
            raise Refused("Google Colab is not authenticated; run /login")

        with (
            patch.object(colab, "_account", REAL_ACCOUNT),
            patch.multiple(colab, host_call=host, HostErrorType=Refused),
            self.assertRaises(colab.ColabError) as cm,
        ):
            await colab._account()
        self.assertEqual(calls, ["colab.account"])
        self.assertIn("not authenticated", str(cm.exception))

    async def test_instances_query(self) -> None:
        body = (
            b")]}'\n"
            + json.dumps(
                {
                    "assignments": [
                        {
                            "endpoint": "gpu-t4-s-12345",
                            "name": "colab-t4",
                            "variant": "GPU",
                            "accelerator": "T4",
                            "shape": "standard",
                            "status": "active",
                            "runtimeProxyInfo": {
                                "url": "https://vm1.colab.googleusercontent.com",
                                "token": "proxy-tok-123",
                                "tokenExpiresInSeconds": 3600,
                            },
                        }
                    ]
                }
            ).encode()
        )
        with patch.object(colab, "_send", return_value=(200, body)) as send:
            found = await colab.instances()
        self.assertEqual(len(found), 1)
        inst = found[0]
        self.assertEqual(inst.id, "gpu-t4-s-12345")
        self.assertEqual(inst.gpu, "T4")
        self.assertEqual(inst.url, "https://vm1.colab.googleusercontent.com")
        self.assertEqual(inst.token, "proxy-tok-123")
        method, url, headers, _, _ = send.call_args[0]
        self.assertEqual(method, "GET")
        self.assertIn("/tun/m/assignments?authuser=0", url)
        self.assertEqual(headers["Authorization"], "Bearer test-token")
        self.assertEqual(headers["X-Colab-Tunnel"], "Google")

    async def test_status_summary_and_single_lookup(self) -> None:
        with patch.object(colab, "instances", AsyncMock(return_value=[instance()])):
            overall = await colab.status()
            self.assertTrue(overall.authenticated)
            self.assertEqual(overall.email, "user@example.com")
            self.assertEqual(overall.active, 1)
            self.assertIn("gpu-t4-1", str(overall))
            self.assertEqual((await colab.status("gpu-t4-1")).id, "gpu-t4-1")
            self.assertEqual((await colab.status("dev-t4")).id, "gpu-t4-1")
            with self.assertRaises(colab.ColabError):
                await colab.status("missing-instance")

    async def test_launch_provisions_with_the_xsrf_token(self) -> None:
        xsrf = b')]}\'\n{"token": "xsrf-token-123"}'
        assigned = json.dumps(
            {
                "assignment": {
                    "endpoint": "gpu-t4-assigned-999",
                    "variant": "GPU",
                    "accelerator": "T4",
                    "shape": "highmem",
                    "runtimeProxyInfo": {"url": "https://vm", "token": "tok-t4"},
                }
            }
        ).encode()
        with patch.object(
            colab, "_send", side_effect=[(200, xsrf), (200, assigned)]
        ) as send:
            inst = await colab.launch(gpu="T4", mem="high")
        self.assertEqual(inst.id, "gpu-t4-assigned-999")
        self.assertEqual(inst.mem, "high")
        (m1, u1, _, b1, _), (m2, u2, h2, b2, _) = (c[0] for c in send.call_args_list)
        self.assertEqual(m1, "GET")
        for part in (
            "/tun/m/assign",
            "authuser=0",
            "variant=GPU",
            "accelerator=T4",
            "shape=hm",
        ):
            self.assertIn(part, u1)
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(u1).query)
        self.assertEqual(len(query.get("nbh", [])), 1)
        nbh = query["nbh"][0]
        self.assertEqual(len(nbh), 44)
        self.assertNotIn("-", nbh)
        self.assertTrue(nbh.endswith("."))
        self.assertIsNone(b1)
        self.assertEqual(m2, "POST")
        self.assertIn("/tun/m/assign", u2)
        self.assertEqual(h2["X-Goog-Colab-Token"], "xsrf-token-123")
        self.assertIsNone(b2)

    async def test_launch_returns_an_existing_assignment(self) -> None:
        existing = json.dumps(
            {
                "endpoint": "gpu-t4-existing-111",
                "variant": "GPU",
                "accelerator": "T4",
                "runtimeProxyInfo": {"url": "https://vm", "token": "tok"},
            }
        ).encode()
        with patch.object(colab, "_send", return_value=(200, existing)) as send:
            inst = await colab.launch(gpu="T4")
        self.assertEqual(inst.id, "gpu-t4-existing-111")
        self.assertEqual(send.call_count, 1)

    async def test_launch_capacity_exhausted(self) -> None:
        with (
            patch.object(colab, "_send", return_value=(503, b"Resource exhausted")),
            self.assertRaises(colab.ColabError) as cm,
        ):
            await colab.launch(gpu="A100")
        self.assertIn("capacity exhausted", str(cm.exception))
        self.assertEqual(cm.exception.status, 503)

    async def test_stop_instance_and_already_stopped(self) -> None:
        xsrf = b')]}\'\n{"token": "unassign-xsrf-456"}'
        with patch.object(
            colab, "_send", side_effect=[(200, xsrf), (204, b"")]
        ) as send:
            result = await colab.stop("gpu-t4-s-12345")
        self.assertTrue(result.success)
        (m1, u1, _, _, _), (m2, u2, h2, _, _) = (c[0] for c in send.call_args_list)
        self.assertEqual((m1, m2), ("GET", "POST"))
        for url in (u1, u2):
            self.assertIn("/tun/m/unassign/gpu-t4-s-12345", url)
        self.assertEqual(h2["X-Goog-Colab-Token"], "unassign-xsrf-456")

        with patch.object(colab, "_send", return_value=(404, b"Not Found")):
            result = await colab.stop("already-stopped")
        self.assertFalse(result.success)
        self.assertIn("not found or already stopped", str(result.message))

    async def test_connect_names_the_host_in_memory_and_leaves_ssh_config_alone(
        self,
    ) -> None:
        ssh = Path(self.home) / ".ssh"
        (ssh / "id_ed25519.pub").write_text("ssh-ed25519 AAAA test@box\n")
        live = instance(
            url="https://vm.colab.googleusercontent.com", token="proxy tok/1"
        )
        reached = AsyncMock(return_value="connection")
        with (
            patch.object(colab, "instances", AsyncMock(return_value=[live])),
            patch.object(colab.remote, "connect", reached),
        ):
            result = await live.connect(remote_cwd="/content/project")

        self.assertEqual(result, "connection")
        reached.assert_awaited_once_with(
            "colab-gpu-t4-1",
            remote_cwd="/content/project",
            python="/usr/bin/python3",
            modules=None,
            timeout=60.0,
        )
        self.assertEqual(list(ssh.iterdir()), [ssh / "id_ed25519.pub"])

        argv = albedo_ssh.base("colab-gpu-t4-1")
        options = [argv[i + 1] for i, arg in enumerate(argv) if arg == "-o"]
        self.assertTrue(options[0].startswith("ProxyCommand="))
        self.assertIn("-m albedo_ws", options[0])
        self.assertLess(
            options.index("StrictHostKeyChecking=no"),
            options.index("StrictHostKeyChecking=accept-new"),
        )
        self.assertIn("User=root", options)

        environment = albedo_ssh.env("colab-gpu-t4-1")
        self.assertEqual(
            environment["ALBEDO_WS_URL"],
            "wss://vm.colab.googleusercontent.com/colab/ssh?colab-runtime-proxy-token=proxy+tok%2F1",
        )
        self.assertEqual(
            json.loads(environment["ALBEDO_WS_HEADERS"]),
            {"X-Colab-Ssh-Pubkey": "ssh-ed25519 AAAA test@box"},
        )
        self.assertNotIn("wss://", " ".join(argv))
        self.assertNotIn("proxy+tok", " ".join(argv))
        self.assertNotIn("ALBEDO_WS_URL", albedo_ssh.env("other-host"))

        with patch.object(colab, "_send", return_value=(404, b"")):
            await colab.stop(live)
        self.assertNotIn("colab-gpu-t4-1", albedo_ssh.ALIASES)

    async def test_connect_needs_a_runtime_proxy_and_a_public_key(self) -> None:
        waiting = instance()
        with (
            patch.object(colab, "instances", AsyncMock(return_value=[waiting])),
            self.assertRaises(colab.ColabError),
        ):
            await colab.connect("gpu-t4-1")

        ready = instance(url="https://vm", token="t")
        with (
            patch.object(colab, "instances", AsyncMock(return_value=[ready])),
            self.assertRaises(colab.ColabError),
        ):
            await colab.connect("gpu-t4-1")
        self.assertEqual(albedo_ssh.ALIASES, {})

    def test_importing_the_plugin_does_not_import_pydantic(self) -> None:
        # Loading the plugin at kernel startup must not pay for Pydantic;
        # its models build lazily on the first assignment parse.
        code = (
            "import sys\n"
            f"sys.path.insert(0, {str(ROOT / 'python')!r})\n"
            "from albedo_plugins import colab\n"
            "assert 'pydantic' not in sys.modules, 'colab import loaded pydantic'\n"
            "colab._parse_instance({'endpoint': 'e1'})\n"
            "assert 'pydantic' in sys.modules, "
            "'assignment parse should build its models'\n"
        )
        result = subprocess.run(
            [sys.executable, "-c", code], capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_parse_instance_preserves_aliases_defaults_and_raw(self) -> None:
        full = colab._parse_instance(
            {
                "endpoint": "gpu-1",
                "name": "dev",
                "variant": "TPU",
                "accelerator": "v5e1",
                "shape": "highmem",
                "status": "active",
                "runtimeProxyInfo": {
                    "url": "https://vm",
                    "token": "proxy-tok",
                    "tokenExpiresInSeconds": 3600,
                },
                "unknownServerField": {"kept": True},
            }
        )
        self.assertIsInstance(full, colab.ColabInstance)
        self.assertEqual((full.id, full.endpoint), ("gpu-1", "gpu-1"))
        self.assertEqual(full.tpu, "v5e1")
        self.assertEqual(full.mem, "high")
        self.assertEqual(full.token, "proxy-tok")
        self.assertEqual(full.token_expires_in, 3600)
        self.assertEqual(full.raw["unknownServerField"], {"kept": True})

        minimal = colab._parse_instance({"id": "only-id"})
        self.assertEqual(minimal.id, "only-id")
        self.assertEqual(minimal.variant, "GPU")
        self.assertEqual(minimal.shape, "standard")
        self.assertEqual(minimal.status, "active")
        self.assertIsNone(minimal.name)
        self.assertIsNone(minimal.url)
        self.assertIsNone(minimal.token)
        self.assertEqual(
            colab._parse_instance({"endpoint": "", "id": "fallback"}).id,
            "fallback",
        )

    def test_malformed_assignment_is_field_specific_and_never_leaks_token(self) -> None:
        secret = "proxy-secret-never-in-error"
        cases = (
            ({"endpoint": 123}, "endpoint"),
            ({"name": "no-id"}, "endpoint"),
            ({"endpoint": "e", "variant": 42}, "variant"),
            ({"endpoint": "e", "accelerator": ["T4"]}, "accelerator"),
            (
                {
                    "endpoint": "e",
                    "runtimeProxyInfo": {
                        "token": secret,
                        "tokenExpiresInSeconds": "not-a-number",
                    },
                },
                "runtimeProxyInfo.tokenExpiresInSeconds",
            ),
            (
                {"endpoint": "e", "runtimeProxyInfo": ["not-an-object"]},
                "runtimeProxyInfo",
            ),
            (
                {
                    "endpoint": "e",
                    "runtimeProxyInfo": {"token": {"value": secret}},
                },
                "runtimeProxyInfo.token",
            ),
        )
        for payload, field in cases:
            with self.subTest(field=field):
                with self.assertRaises(colab.ColabError) as cm:
                    colab._parse_instance(payload)
                self.assertIn(field, str(cm.exception))
                self.assertNotIn(secret, str(cm.exception))

    async def test_instances_reject_malformed_payloads(self) -> None:
        bodies = (
            ({"assignments": "not-a-list"}, "assignments"),
            ({"noAssignments": []}, "assignments"),
            ({"assignments": [{"endpoint": "e", "shape": 99}]}, "assignments[0].shape"),
            ({"assignments": [42]}, "assignments[0]"),
            ({"assignments": [{"name": "no-id"}]}, "assignments[0].endpoint"),
            ([{"endpoint": "e", "status": {}}], "assignments[0].status"),
            ("not-an-object", "assignments"),
        )
        for payload, field in bodies:
            with self.subTest(field=field):
                body = b")]}'\n" + json.dumps(payload).encode()
                with (
                    patch.object(colab, "_send", return_value=(200, body)),
                    self.assertRaises(colab.ColabError) as cm,
                ):
                    await colab.instances()
                self.assertIn(field, str(cm.exception))
                self.assertNotIn("test-token", str(cm.exception))

        bare = b")]}'\n" + json.dumps([{"id": "bare-1"}]).encode()
        with patch.object(colab, "_send", return_value=(200, bare)):
            found = await colab.instances()
        self.assertEqual([inst.id for inst in found], ["bare-1"])
        self.assertEqual(found[0].variant, "GPU")

    async def test_launch_rejects_malformed_assignment_without_leaking_token(
        self,
    ) -> None:
        secret = "launch-secret-never-in-error"
        assigned = json.dumps(
            {
                "assignment": {
                    "endpoint": "gpu-1",
                    "runtimeProxyInfo": {
                        "token": secret,
                        "tokenExpiresInSeconds": {},
                    },
                }
            }
        ).encode()
        with (
            patch.object(colab, "_send", return_value=(200, assigned)),
            self.assertRaises(colab.ColabError) as cm,
        ):
            await colab.launch(gpu="T4")
        self.assertIn("runtimeProxyInfo.tokenExpiresInSeconds", str(cm.exception))
        self.assertNotIn(secret, str(cm.exception))

    def test_setup_exports(self) -> None:
        loop = asyncio.new_event_loop()
        api = PythonApi(
            loop,
            lambda m, a: asyncio.sleep(0),
            RuntimeError,
            Capture,
            64 * 1024,
            lambda e: None,
            lambda c: None,
            lambda cls: None,
        )
        with patch.multiple(
            colab, host_call=colab.host_call, HostErrorType=colab.HostErrorType
        ):
            exports = colab.setup(api)
            self.assertIs(colab.HostErrorType, RuntimeError)
        loop.close()
        self.assertEqual(
            sorted(exports),
            [
                "ColabError",
                "ColabInstance",
                "ColabSshSessionError",
                "ColabStatus",
                "colab",
            ],
        )
        self.assertIs(exports["colab"], colab.colab)

    async def test_failed_connect_classifies_only_the_specific_refusal(self) -> None:
        (Path(self.home) / ".ssh" / "id_ed25519.pub").write_text(
            "ssh-ed25519 AAAA test"
        )
        for status, body, occupied in (
            (429, b'{"error":"already-active-session"}', True),
            (429, b'{"error":"rate-limit"}', False),
            (502, b"already-active-session", False),
            (101, b"", False),
        ):
            with (
                self.subTest(status=status, body=body),
                runtime_proxy(status, body) as (url, requests),
            ):
                live = instance(url=url, token="secret/never-log")
                original = colab.RemoteError("original failure")
                with (
                    patch.object(colab, "instances", AsyncMock(return_value=[live])),
                    patch.object(
                        colab.remote, "connect", AsyncMock(side_effect=original)
                    ),
                    self.assertRaises(
                        colab.ColabSshSessionError if occupied else colab.RemoteError
                    ) as caught,
                ):
                    await colab.connect(live)
                if occupied:
                    assert isinstance(caught.exception, colab.ColabSshSessionError)
                    self.assertEqual(caught.exception.status, 429)
                    self.assertNotIn(live.token, str(caught.exception))
                    self.assertIn("destroys the VM", str(caught.exception))
                else:
                    self.assertIs(caught.exception, original)
                path, headers = requests[0]
                self.assertIn("/colab/ssh?", path)
                self.assertEqual(headers["Upgrade"], "websocket")
                self.assertEqual(headers["X-Colab-Ssh-Pubkey"], "ssh-ed25519 AAAA test")
                self.assertEqual(headers["Sec-WebSocket-Version"], "13")

    async def test_probe_network_failure_preserves_original_error(self) -> None:
        (Path(self.home) / ".ssh" / "id_ed25519.pub").write_text(
            "ssh-ed25519 AAAA test"
        )
        with socket.socket() as closed:
            closed.bind(("127.0.0.1", 0))
            url = f"http://127.0.0.1:{closed.getsockname()[1]}"
        live = instance(url=url, token="secret")
        original = colab.RemoteError("original")
        with (
            patch.object(colab, "instances", AsyncMock(return_value=[live])),
            patch.object(colab.remote, "connect", AsyncMock(side_effect=original)),
            self.assertRaises(colab.RemoteError) as caught,
        ):
            await colab.connect(live)
        self.assertIs(caught.exception, original)

    async def test_success_does_not_probe(self) -> None:
        (Path(self.home) / ".ssh" / "id_ed25519.pub").write_text(
            "ssh-ed25519 AAAA test"
        )
        with runtime_proxy(101, b"") as (url, requests):
            live = instance(url=url, token="secret")
            with (
                patch.object(colab, "instances", AsyncMock(return_value=[live])),
                patch.object(
                    colab.remote, "connect", AsyncMock(return_value="connection")
                ),
            ):
                self.assertEqual(await colab.connect(live), "connection")
        self.assertEqual(requests, [])

    async def test_runtime_helpers_refresh_and_quote_paths_without_ssh(self) -> None:
        response = {"type": "file", "content": "hello"}
        for name, path, route in (
            ("status", "", "/api/status"),
            ("contents", "a ?#%/b", "/api/contents/a%20%3F%23%25/b"),
            ("read", "text", "/api/contents/text"),
        ):
            with runtime_proxy(200, json.dumps(response).encode()) as (url, requests):
                live = instance(url=url, token="secret")
                with (
                    patch.object(
                        colab, "instances", AsyncMock(return_value=[live])
                    ) as listing,
                    patch.object(colab.remote, "connect", AsyncMock()) as ssh,
                ):
                    if name == "status":
                        result = await colab.runtime_status(live)
                    elif name == "contents":
                        result = await colab.contents(live, path)
                    else:
                        result = await colab.read(live, path)
                self.assertEqual(result, "hello" if name == "read" else response)
                listing.assert_awaited_once()
                ssh.assert_not_called()
                self.assertEqual(urllib.parse.urlsplit(requests[0][0]).path, route)

    async def test_pull_resume_and_ignored_range(self) -> None:
        for status, body, headers in (
            (206, b"def", {"Content-Range": "bytes 3-5/6"}),
            (200, b"abcdef", {"Content-Length": "6"}),
        ):
            with (
                self.subTest(status=status),
                runtime_proxy(status, body, headers) as (url, requests),
            ):
                live = instance(url=url, token="secret")
                local = Path(self.home) / "download"
                local.write_bytes(b"abc")
                with patch.object(colab, "instances", AsyncMock(return_value=[live])):
                    result = await colab.pull(live, "remote ?#", local)
                self.assertEqual(result, local)
                self.assertEqual(local.read_bytes(), b"abcdef")
                self.assertEqual(requests[0][1]["Range"], "bytes=3-")
                self.assertIn("/files/remote%20%3F%23?", requests[0][0])

    async def test_pull_rejects_bad_ranges_and_http_errors_without_overwriting(
        self,
    ) -> None:
        for status, headers in (
            (206, {"Content-Range": "bytes 0-2/3"}),
            (206, {"Content-Range": "garbage"}),
            (416, {}),
            (403, {}),
        ):
            with (
                self.subTest(status=status),
                runtime_proxy(status, b"xyz", headers) as (url, _),
            ):
                local = Path(self.home) / "download"
                local.write_bytes(b"abc")
                with self.assertRaises(colab.ColabError) as caught:
                    await asyncio.to_thread(
                        colab._pull, url + "?token=secret", local, True, None
                    )
                self.assertEqual(local.read_bytes(), b"abc")
                self.assertNotIn("secret", str(caught.exception))

    async def test_pull_detects_truncation_and_keeps_partial_file(self) -> None:
        with runtime_proxy(206, b"d", {"Content-Range": "bytes 3-5/6"}) as (url, _):
            local = Path(self.home) / "download"
            local.write_bytes(b"abc")
            with self.assertRaisesRegex(colab.ColabError, "incomplete"):
                await asyncio.to_thread(colab._pull, url, local, True, None)
            self.assertEqual(local.read_bytes(), b"abcd")

    async def test_pull_fresh_multichunk_file_replaces_local_when_resume_disabled(
        self,
    ) -> None:
        body = b"x" * ((2 << 20) + 17)
        with runtime_proxy(200, body, {"Content-Length": str(len(body))}) as (
            url,
            requests,
        ):
            local = Path(self.home) / "nested" / "download"
            local.parent.mkdir()
            local.write_bytes(b"old")
            await asyncio.to_thread(colab._pull, url, local, False, None)
            self.assertEqual(local.read_bytes(), body)
            self.assertNotIn("Range", requests[0][1])
