"""The web gateway's background lifecycle and sign-in through the real CLI and
daemon.

The shell's revalidation, the tailscale serve claim, and the origin and
network rules are Go tests in cli/internal/webui, and the background
gateway's options, relaunch, tailnet handler and stop in cli/internal/cli
(web_background_test, web_stop_test). This scenario keeps the background
process, its manifest, and the sign-in cookie it hands a browser.
"""

import http.cookiejar
import json
import re
import unittest
import urllib.error
import urllib.request

from harness import Albedo, exclusive_class


@exclusive_class
class WebTest(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Albedo(providers={}).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(self.app.cli, "web", "--stop")
        (self.app.workspace / "index.html").write_text("<p>web fixture</p>")
        self.app.env["ALBEDO_WEB_DIST"] = str(self.app.workspace)

    def web(self, *args: str) -> str:
        # A gateway on this computer alone opens without sign-in unless asked.
        out = self.app.cli("web", "--local", "--no-open", "--no-auth=false", *args)
        match = re.search(r"http://127\.0\.0\.1:\d+/\?key=\S+", out)
        self.assertIsNotNone(match, out)
        assert match is not None
        return match[0]

    def browser(self, link: str) -> urllib.request.OpenerDirector:
        jar = http.cookiejar.CookieJar()
        client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
        with client.open(link, timeout=30) as response:
            self.assertIn(b"web fixture", response.read())
        # A browser closing must not sign it out: the cookie has an expiry.
        (cookie,) = list(jar)
        self.assertIsNotNone(cookie.expires)
        return client

    def test_background_lifecycle_and_sign_in(self) -> None:
        link = self.web("--port", "0")
        client = self.browser(link)
        base = link.split("/?")[0]
        with client.open(base + "/api/server", timeout=30) as response:
            self.assertEqual(json.load(response)["state"], "ready")
        self.assertEqual(self.web(), link)
        rotated = self.web("--new-link")
        self.assertNotEqual(rotated, link)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            client.open(rotated.split("/?")[0] + "/api/sessions", timeout=30)
        self.assertEqual(caught.exception.code, 401)
        client = self.browser(rotated)
        link = rotated
        base = rotated.split("/?")[0]
        self.app.cli("web", "--stop")
        with self.assertRaises(urllib.error.URLError):
            client.open(base + "/api/sessions", timeout=3)
        restarted = self.web("--port", "0")
        self.assertEqual(restarted.split("key=")[1], link.split("key=")[1])
