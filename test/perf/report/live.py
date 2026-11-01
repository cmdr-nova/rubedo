"""Optional live observation: the provider token stays in this uid's gateway.

run.py runs as perf-agent (see isolation.py) against a loopback gateway that
this process serves. The gateway forwards only the model list and chat
completions to one upstream base URL, replaces any Authorization header with
the provider token, and refuses requests past the run's budget. Bonsai is used
when BONSAI_URL and BONSAI_TOKEN are both set, OpenRouter otherwise. Live never
gates and is never retried.
"""

from __future__ import annotations

import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from render import SCANNER

OPENROUTER = "https://openrouter.ai/api/v1"
ROUTES = {("GET", "/v1/models"), ("POST", "/v1/chat/completions")}
MAX_BODY = 8 * 1048576
FORWARDED_HEADERS = ("content-type", "accept", "user-agent")


class Gateway:
    """Loopback HTTP server that forwards allowed routes with the key attached."""

    def __init__(self, base, key, budget, concurrency=None):
        upstream = urllib.parse.urlsplit(base.rstrip("/"))
        self.scheme, self.upstream, self.prefix = (
            upstream.scheme,
            upstream.netloc,
            upstream.path,
        )
        self.key, self.budget = key, budget
        # Fan-out scenarios start chats together; an upstream that serves one
        # at a time answers the rest 429, so they queue here instead.
        self.slots = threading.BoundedSemaphore(concurrency) if concurrency else None
        self.lock = threading.Lock()
        self.forwarded = 0
        self.statuses = {}
        gateway = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_GET(self):
                gateway.handle(self)

            def do_POST(self):
                gateway.handle(self)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}/v1"

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()

    def refuse(self, handler, status, message):
        body = json.dumps({"error": {"message": message}}).encode()
        handler.send_response(status)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        # The request body may be unread; never reuse this connection.
        handler.close_connection = True

    def handle(self, handler):
        path = handler.path.split("?", 1)[0]
        if (handler.command, path) not in ROUTES:
            return self.refuse(handler, 403, "route not forwarded by the perf gateway")
        length = int(handler.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            return self.refuse(handler, 413, "request body too large")
        body = handler.rfile.read(length) if length else None
        with self.lock:
            if self.forwarded >= self.budget:
                self.statuses["budget"] = self.statuses.get("budget", 0) + 1
                return self.refuse(
                    handler, 429, "perf gateway request budget exhausted"
                )
            self.forwarded += 1
        headers = {
            name: handler.headers[name]
            for name in FORWARDED_HEADERS
            if handler.headers.get(name)
        }
        headers["Authorization"] = f"Bearer {self.key}"
        connection_class = (
            http.client.HTTPSConnection
            if self.scheme == "https"
            else http.client.HTTPConnection
        )
        if self.slots is None:
            return self.forward(handler, connection_class, path, body, headers)
        with self.slots:
            return self.forward(handler, connection_class, path, body, headers)

    def forward(self, handler, connection_class, path, body, headers):
        connection = connection_class(self.upstream, timeout=300)
        try:
            upstream_path = self.prefix + path.removeprefix("/v1")
            connection.request(
                handler.command, upstream_path, body=body, headers=headers
            )
            response = connection.getresponse()
        except OSError:
            self.count(502)
            return self.refuse(handler, 502, "upstream unreachable")
        self.count(response.status)
        handler.send_response(response.status)
        handler.send_header(
            "Content-Type", response.getheader("Content-Type", "application/json")
        )
        handler.send_header("Transfer-Encoding", "chunked")
        handler.end_headers()
        try:
            while chunk := response.read1(65536):
                handler.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                handler.wfile.flush()
            handler.wfile.write(b"0\r\n\r\n")
        finally:
            connection.close()

    def count(self, status):
        with self.lock:
            self.statuses[str(status)] = self.statuses.get(str(status), 0) + 1


def remaining_free_requests(key):
    request = urllib.request.Request(
        "https://openrouter.ai/api/v1/key", headers={"Authorization": f"Bearer {key}"}
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        remaining = json.load(response)["data"]["free_model_daily_requests"][
            "remaining"
        ]
    if not isinstance(remaining, int) or isinstance(remaining, bool):
        raise ValueError("free quota remaining is not an integer")
    return remaining


def first_model(base, token):
    request = urllib.request.Request(
        base.rstrip("/") + "/models", headers={"Authorization": f"Bearer {token}"}
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)["data"][0]["id"]


def observe(root, sandbox, runner_env):
    """Write live-status.json under root, and live.json when the run completes."""
    event = os.environ.get("TANGLED_PIPELINE_KIND", "")
    ref = os.environ.get("TANGLED_REF", os.environ.get("TANGLED_REF_NAME", ""))
    bonsai, bonsai_token = os.environ.get("BONSAI_URL"), os.environ.get("BONSAI_TOKEN")
    key = os.environ.get("OPENROUTER_API_KEY")
    if bonsai and not bonsai_token:
        print("bonsai: BONSAI_TOKEN unset; BONSAI_URL ignored", flush=True)
    status = {"status": "skipped"}
    if bonsai and bonsai_token:
        status.update(provider="bonsai", model="")
    else:
        status.update(provider="openrouter", model=os.environ["PERF_LIVE_MODEL"])
    if not (
        event == "manual" or (event == "push" and ref in ("main", "refs/heads/main"))
    ):
        status["reason"] = "event"
    elif status["provider"] == "bonsai":
        status.update(live_bonsai(root, sandbox, runner_env, bonsai, bonsai_token))
    elif not key:
        status["reason"] = "OPENROUTER_API_KEY unset"
    else:
        status.update(live_openrouter(root, sandbox, runner_env, key, status["model"]))
    path = Path(root) / "live-status.json"
    SCANNER.write_json(path, status)
    print(f"live {status['status']}: {status['reason']}", flush=True)
    return path


def live_bonsai(root, sandbox, runner_env, base, token):
    # Bonsai serves one caller at a time and answers 429 while busy, for example
    # to another live run. Wait for it before starting; never once started.
    deadline = time.monotonic() + int(os.environ["PERF_BONSAI_WAIT_SECONDS"])
    while True:
        try:
            model = first_model(base, token)
            break
        except urllib.error.HTTPError as error:
            error.close()
            if error.code != 429:
                return {
                    "status": "failed",
                    "reason": f"bonsai models HTTP {error.code}",
                }
            if time.monotonic() >= deadline:
                return {"reason": "bonsai busy"}
            print("bonsai busy; waiting 30 s", flush=True)
            time.sleep(30)
        except (OSError, KeyError, IndexError, ValueError) as error:
            return {
                "status": "failed",
                "reason": f"bonsai unavailable: {type(error).__name__}",
            }
    rate = os.environ["PERF_BONSAI_RATE"]
    budget = int(os.environ["PERF_LIVE_MAX_REQUESTS"])
    outcome = run_live(
        root,
        sandbox,
        runner_env,
        "bonsai",
        base,
        token,
        model,
        rate,
        budget,
        concurrency=1,
    )
    return {"model": model, **outcome}


def live_openrouter(root, sandbox, runner_env, key, model):
    try:
        remaining = remaining_free_requests(key)
    except urllib.error.HTTPError as error:
        return {"status": "failed", "reason": f"quota endpoint HTTP {error.code}"}
    except (OSError, KeyError, TypeError, ValueError) as error:
        return {
            "status": "failed",
            "reason": f"quota unavailable: {type(error).__name__}",
        }
    budget = int(os.environ["PERF_LIVE_MAX_REQUESTS"])
    # Admit only with room for two full runs, so a run never ends on quota.
    minimum = 2 * budget
    if remaining < minimum:
        return {"reason": "quota", "remaining": remaining}
    rate = os.environ["PERF_LIVE_RATE"]
    outcome = run_live(
        root,
        sandbox,
        runner_env,
        "openrouter",
        OPENROUTER,
        key,
        model,
        rate,
        budget,
    )
    return {"remaining": remaining, **outcome}


def run_live(
    root,
    sandbox,
    runner_env,
    provider,
    base,
    token,
    model,
    rate,
    budget,
    concurrency=None,
):
    output = sandbox.directory / "live.json"
    with Gateway(base, token, budget, concurrency) as gateway:
        argv = [
            "python3",
            "test/perf/run.py",
            "--mode",
            "live",
            "--runs",
            "1",
            "--out",
            str(output),
            "--provider",
            provider,
            "--url",
            gateway.url,
            "--model",
            model,
            "--key-env",
            "PERF_GATEWAY_TOKEN",
            "--rate",
            rate,
        ]
        # perf-agent never sees the token; albedo's provider config needs some token.
        environment = dict(runner_env, PERF_GATEWAY_TOKEN="perf-gateway-placeholder")
        try:
            exit_code = sandbox.run(argv, environment, timeout=1800).returncode
        except subprocess.TimeoutExpired:
            exit_code = None
    data = sandbox.read(output)
    if data is not None:
        SCANNER.check(data, label="live result")
        (Path(root) / "live.json").write_bytes(data)
    statuses = gateway.statuses
    summary = {"requests": gateway.forwarded, "upstream": statuses}
    if exit_code == 0:
        return {"status": "complete", "reason": "", **summary}
    if statuses.get("budget"):
        reason = "gateway request budget exhausted"
    elif statuses.get("429"):
        reason = "HTTP 429: rate limit"
    elif statuses.get("404"):
        reason = "model unavailable"
    elif exit_code is None:
        reason = "live run timed out after 30 minutes"
    else:
        reason = "provider or scenario failure; see pipeline log"
    return {"status": "failed", "reason": reason, **summary}
