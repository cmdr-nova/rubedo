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
import urllib.error
import urllib.request
from contextlib import ExitStack
from types import TracebackType
from typing import Self

import pytest

from harness import Albedo


class Web:
    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            self.app = self.stack.enter_context(Albedo(providers={}))
            self.stack.callback(self.app.cli, "web", "--stop")
            (self.app.workspace / "index.html").write_text("<p>web fixture</p>")
            self.app.env["ALBEDO_WEB_DIST"] = str(self.app.workspace)
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def web(self, *args: str) -> str:
        # A gateway on this computer alone opens without sign-in unless asked.
        out = self.app.cli("web", "--local", "--no-open", "--no-auth=false", *args)
        match = re.search(r"http://127\.0\.0\.1:\d+/\?key=\S+", out)
        assert match is not None, out
        assert match is not None
        return match[0]

    def browser(self, link: str) -> urllib.request.OpenerDirector:
        jar = http.cookiejar.CookieJar()
        client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
        with client.open(link, timeout=30) as response:
            assert b"web fixture" in response.read()
        # A browser closing must not sign it out: the cookie has an expiry.
        (cookie,) = list(jar)
        assert cookie.expires is not None
        return client


def test_background_lifecycle_and_sign_in() -> None:
    with Web() as gateway:
        link = gateway.web("--port", "0")
        client = gateway.browser(link)
        base = link.split("/?")[0]
        with client.open(base + "/api/server", timeout=30) as response:
            assert json.load(response)["state"] == "ready"
        assert gateway.web() == link
        rotated = gateway.web("--new-link")
        assert rotated != link
        with pytest.raises(urllib.error.HTTPError) as caught:
            client.open(rotated.split("/?")[0] + "/api/sessions", timeout=30)
        assert caught.value.code == 401
        client = gateway.browser(rotated)
        link = rotated
        base = rotated.split("/?")[0]
        gateway.app.cli("web", "--stop")
        with pytest.raises(urllib.error.URLError):
            client.open(base + "/api/sessions", timeout=3)
        restarted = gateway.web("--port", "0")
        assert restarted.split("key=")[1] == link.split("key=")[1]
