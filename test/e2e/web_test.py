"""Detached web lifecycle and browser sign-in through the real CLI and daemon."""

import http.cookiejar
import json
import re
import socket
import subprocess
import unittest
import urllib.error
import urllib.request

from harness import Albedo, exclusive


@exclusive
class WebTest(unittest.TestCase):
    def setUp(self):
        self.app = Albedo(providers={}).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(self.app.cli, "web", "--stop")
        (self.app.workspace / "index.html").write_text("<p>web fixture</p>")
        self.app.env["ALBEDO_WEB_DIST"] = str(self.app.workspace)

    def web(self, *args):
        out = self.app.cli("web", "--local", "--no-open", *args)
        match = re.search(r"http://127\.0\.0\.1:\d+/\?key=\S+", out)
        self.assertIsNotNone(match, out)
        assert match is not None
        return match[0]

    def browser(self, link):
        client = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        )
        with client.open(link, timeout=3) as response:
            self.assertIn(b"web fixture", response.read())
        return client

    def test_background_lifecycle_and_sign_in(self):
        link = self.web("--port", "0")
        client = self.browser(link)
        base = link.split("/?")[0]
        with client.open(base + "/api/server", timeout=3) as response:
            self.assertEqual(json.load(response)["state"], "ready")
        self.assertEqual(self.web(), link)
        rotated = self.web("--new-link")
        self.assertNotEqual(rotated, link)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            client.open(rotated.split("/?")[0] + "/api/sessions", timeout=3)
        self.assertEqual(caught.exception.code, 401)
        client = self.browser(rotated)
        link = rotated
        base = rotated.split("/?")[0]
        self.app.cli("web", "--stop")
        with self.assertRaises(urllib.error.URLError):
            client.open(base + "/api/sessions", timeout=3)
        restarted = self.web("--port", "0")
        self.assertEqual(restarted.split("key=")[1], link.split("key=")[1])

    def test_busy_port_explains_startup_failure_without_waiting(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            command = self.app.daemon.start_cli(
                "web",
                "--local",
                "--no-open",
                "--port",
                str(listener.getsockname()[1]),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            try:
                _, err = command.communicate(timeout=10)
            finally:
                if command.poll() is None:
                    command.kill()
                    command.communicate()
            self.assertNotEqual(command.returncode, 0)
            self.assertIn("address already in use", err.decode().lower())
