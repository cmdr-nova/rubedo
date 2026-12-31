"""Python kernels send Albedo's User-Agent on stdlib HTTP fetches by default.

Cells and plugins that use `urllib.request` or `http.client` without an explicit
`User-Agent` header identify as Albedo instead of `Python-urllib/...`, while
leaving those modules unloaded until first import and preserving explicit
caller headers.
"""

import http.server
import json
import sys
import threading
from contextlib import closing
from pathlib import Path
from typing import override
from unittest.mock import patch
from urllib.request import Request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(
    0, str(Path(__file__).resolve().parents[3] / "python" / "runtime" / "process")
)
sys.path.insert(
    0, str(Path(__file__).resolve().parents[3] / "python" / "runtime" / "services")
)

import albedo_discord
import albedo_user_agent
import albedo_uv
from kernel_owner_support import Kernel


class _EchoUserAgent(http.server.BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        payload = json.dumps({"user_agent": self.headers.get("User-Agent")}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        _ = self.wfile.write(payload)

    @override
    def log_message(self, format: str, *args: object) -> None:
        _ = (format, args)


def _start_echo_server() -> tuple[http.server.ThreadingHTTPServer, str, int]:
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _EchoUserAgent)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    host, port = server.server_address[:2]
    return server, str(host), int(port)


def test_kernel_sets_default_user_agent_lazily_and_preserves_overrides() -> None:
    server, host, port = _start_echo_server()
    url = f"http://{host}:{port}/"
    try:
        with closing(Kernel()) as kernel:
            boot_check = kernel.execute(
                "import json, sys\n"
                "print(json.dumps({"
                "'urllib': 'urllib.request' in sys.modules, "
                "'http': 'http.client' in sys.modules"
                "}))"
            )
            assert boot_check["status"] == "ok", boot_check
            assert json.loads(boot_check["output"]) == {"urllib": False, "http": False}

            cell = kernel.execute(
                f"""
import http.client
import importlib
import inspect
import json
import urllib.request

def read_json(resp):
    with resp:
        return json.loads(resp.read())["user_agent"]

results = {{}}
results["urlopen"] = read_json(urllib.request.urlopen({url!r}))
results["opener"] = read_json(urllib.request.build_opener().open({url!r}))
req_override = urllib.request.Request({url!r}, headers={{"User-Agent": "custom/1"}})
results["req_override"] = read_json(urllib.request.urlopen(req_override))
req_lower = urllib.request.Request({url!r}, headers={{"user-agent": "custom/2"}})
results["req_lower_override"] = read_json(urllib.request.urlopen(req_lower))
custom_opener = urllib.request.build_opener()
custom_opener.addheaders = [("User-Agent", "custom/3")]
results["opener_override"] = read_json(custom_opener.open({url!r}))

conn = http.client.HTTPConnection({host!r}, {port!r})
conn.request("GET", "/")
results["http_client"] = read_json(conn.getresponse())
conn.close()

caller_headers = {{"X-Test": "1"}}
conn = http.client.HTTPConnection({host!r}, {port!r})
conn.request("GET", "/", headers=caller_headers)
results["http_client_with_other_headers"] = read_json(conn.getresponse())
conn.close()
results["caller_headers_unmutated"] = caller_headers == {{"X-Test": "1"}}

conn = http.client.HTTPConnection({host!r}, {port!r})
conn.request("GET", "/", headers={{"User-Agent": "custom/4"}})
results["http_client_override"] = read_json(conn.getresponse())
conn.close()

importlib.reload(urllib.request)
results["after_reload"] = read_json(urllib.request.urlopen({url!r}))
results["loader_name"] = type(urllib.request.__loader__).__name__
src = inspect.getsource(urllib.request.OpenerDirector)
results["source_ok"] = "OpenerDirector" in src
print(json.dumps(results))
"""
            )
            assert cell["status"] == "ok", cell
            got = json.loads(cell["output"])
            expected = albedo_user_agent.USER_AGENT
            assert got == {
                "urlopen": expected,
                "opener": expected,
                "req_override": "custom/1",
                "req_lower_override": "custom/2",
                "opener_override": "custom/3",
                "http_client": expected,
                "http_client_with_other_headers": expected,
                "caller_headers_unmutated": True,
                "http_client_override": "custom/4",
                "after_reload": expected,
                "loader_name": "SourceFileLoader",
                "source_ok": True,
            }
    finally:
        server.shutdown()
        server.server_close()


def test_albedo_uv_requests_send_albedo_user_agent(tmp_path: Path) -> None:
    seen: list[Request] = []

    class _FakeResponse:
        def __init__(self, url: str, body: bytes = b"") -> None:
            self._url = url
            self._body = body

        def __enter__(self) -> _FakeResponse:
            return self

        def __exit__(self, *args: object) -> None:
            _ = args

        def geturl(self) -> str:
            return self._url

        def read(self) -> bytes:
            return self._body

    def fake_urlopen(request: Request, timeout: float = 0) -> _FakeResponse:
        _ = timeout
        seen.append(request)
        if request.get_method() == "HEAD":
            return _FakeResponse("https://github.com/astral-sh/uv/releases/tag/0.9.1")
        return _FakeResponse(request.full_url, b"archive-bytes")

    with (
        patch.object(albedo_uv, "urlopen", fake_urlopen),
        patch.dict("os.environ", {"ALBEDO_HOME": str(tmp_path)}),
    ):
        version = albedo_uv.latest_release()
        data = albedo_uv.archive(version, "aarch64-apple-darwin")

    assert version == "0.9.1"
    assert data == b"archive-bytes"
    assert len(seen) == 2
    assert all(
        req.get_header("User-agent") == albedo_user_agent.USER_AGENT for req in seen
    )


def test_discord_media_download_sends_bot_user_agent() -> None:
    server, host, port = _start_echo_server()
    try:
        base = f"http://{host}:{port}"
        payload = albedo_discord.download_media(
            f"{base}/attachments/file.png", base, None
        )
        assert json.loads(payload) == {"user_agent": albedo_discord.USER_AGENT}
    finally:
        server.shutdown()
        server.server_close()
