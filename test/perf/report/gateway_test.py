"""Catch the live gateway leaking or misrouting the provider key.

The gateway is the only path from perf-agent's processes to OpenRouter. CI
cannot reach a real provider without spending quota, so this drives it against
a local upstream and checks what crosses the boundary.
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading
import time
import unittest
import urllib.error
import urllib.request

import os
from unittest import mock

import live
from live import Gateway


class Upstream:
    def __init__(self):
        self.seen = []
        self.active = self.peak = 0
        self.lock = threading.Lock()
        upstream = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                upstream.seen.append(
                    (self.path, dict(self.headers), self.rfile.read(length))
                )
                with upstream.lock:
                    upstream.active += 1
                    upstream.peak = max(upstream.peak, upstream.active)
                # Long enough that parallel requests would overlap here.
                time.sleep(0.2)
                with upstream.lock:
                    upstream.active -= 1
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for index in range(3):
                    self.wfile.write(f"data: {index}\n\n".encode())
                    self.wfile.flush()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    @property
    def host(self):
        return f"127.0.0.1:{self.server.server_address[1]}"


def post(url, body=b"{}", headers=None):
    request = urllib.request.Request(
        url, data=body, method="POST", headers=headers or {}
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        return response.status, response.read()


class GatewayTest(unittest.TestCase):
    def setUp(self):
        self.upstream = Upstream()
        self.addCleanup(self.upstream.server.shutdown)

    def gateway(self, budget=5, prefix="/api/v1", concurrency=None):
        base = f"http://{self.upstream.host}{prefix}"
        gateway = Gateway(base, "sk-or-v1-real", budget, concurrency)
        gateway.__enter__()
        self.addCleanup(gateway.__exit__)
        return gateway

    def test_key_replaces_caller_authorization_and_body_streams_through(self):
        gateway = self.gateway()
        status, body = post(
            gateway.url + "/chat/completions",
            json.dumps({"model": "m"}).encode(),
            {"Authorization": "Bearer placeholder", "Content-Type": "application/json"},
        )
        self.assertEqual((status, body), (200, b"data: 0\n\ndata: 1\n\ndata: 2\n\n"))
        path, headers, sent = self.upstream.seen[0]
        self.assertEqual(path, "/api/v1/chat/completions")
        self.assertEqual(headers["Authorization"], "Bearer sk-or-v1-real")
        self.assertEqual(json.loads(sent), {"model": "m"})

    def test_other_routes_never_reach_upstream(self):
        gateway = self.gateway()
        with self.assertRaises(urllib.error.HTTPError) as caught:
            post(gateway.url.removesuffix("/v1") + "/api/v1/key")
        caught.exception.close()
        self.assertEqual(caught.exception.code, 403)
        self.assertEqual(self.upstream.seen, [])

    def test_budget_caps_forwarded_requests(self):
        gateway = self.gateway(budget=1)
        post(gateway.url + "/chat/completions")
        with self.assertRaises(urllib.error.HTTPError) as caught:
            post(gateway.url + "/chat/completions")
        caught.exception.close()
        self.assertEqual(caught.exception.code, 429)
        self.assertEqual(len(self.upstream.seen), 1)
        self.assertEqual(gateway.statuses, {"200": 1, "budget": 1})

    def test_upstream_base_path_replaces_v1(self):
        gateway = self.gateway(prefix="/bonsai/v1")
        post(gateway.url + "/chat/completions")
        self.assertEqual(self.upstream.seen[0][0], "/bonsai/v1/chat/completions")

    def test_concurrency_one_queues_parallel_chats(self):
        gateway = self.gateway(concurrency=1)
        threads = [
            threading.Thread(target=post, args=(gateway.url + "/chat/completions",))
            for _ in range(3)
        ]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual((len(self.upstream.seen), self.upstream.peak), (3, 1))


class BusyModels:
    """A /models route that answers 429 a given number of times, then 200."""

    def __init__(self, busy):
        self.calls = 0
        models = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_GET(self):
                models.calls += 1
                ready = models.calls > busy
                body = json.dumps({"data": [{"id": "bonsai-2-27b"}]}).encode()
                self.send_response(200 if ready else 429)
                self.send_header("Content-Length", str(len(body) if ready else 0))
                self.end_headers()
                if ready:
                    self.wfile.write(body)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    @property
    def base(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}/v1"


class BonsaiWaitTest(unittest.TestCase):
    """Two live runs at once must not turn the second into a failed run."""

    def live(self, busy, wait_seconds):
        models = BusyModels(busy)
        self.addCleanup(models.server.shutdown)
        env = {
            "PERF_BONSAI_WAIT_SECONDS": str(wait_seconds),
            "PERF_BONSAI_RATE": "25",
            "PERF_LIVE_MAX_REQUESTS": "250",
        }
        clock = iter(range(0, 100000, 30))
        with (
            mock.patch.dict(os.environ, env),
            mock.patch.object(live.time, "sleep"),
            mock.patch.object(live.time, "monotonic", lambda: next(clock)),
            mock.patch.object(
                live, "run_live", return_value={"status": "complete"}
            ) as ran,
        ):
            outcome = live.live_bonsai(None, None, {}, models.base, "token")
        return outcome, ran, models

    def test_waits_while_busy_then_runs(self):
        outcome, ran, models = self.live(busy=3, wait_seconds=720)
        self.assertEqual(outcome, {"model": "bonsai-2-27b", "status": "complete"})
        self.assertEqual(models.calls, 4)
        self.assertEqual(ran.call_args.kwargs["concurrency"], 1)

    def test_skips_when_bonsai_never_frees(self):
        outcome, ran, _ = self.live(busy=10**6, wait_seconds=720)
        self.assertEqual(outcome, {"reason": "bonsai busy"})
        ran.assert_not_called()


if __name__ == "__main__":
    unittest.main()
