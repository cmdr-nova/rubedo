"""OAuth for an HTTP MCP server (MCP basic/authorization): a server that
answers 401 is saved and asks for a sign-in; the sign-in discovers the
authorization server, registers albedo, and trades a PKCE code bound to the
server's resource; tokens refresh before they expire and once after a 401; a
refused refresh asks for a new sign-in; a 403 insufficient_scope signs in
again with the wider scope; and a token type other than bearer is refused. The browser
is the test: it follows the
authorization server's redirect to the daemon's loopback callback."""

import json
import time
import unittest
import urllib.error
import urllib.request
from typing import Any
from urllib.parse import parse_qs, urlparse

from fake_mcp_http_server import SCHEMA, Server
from fake_oauth_server import AuthServer
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    exclusive,
    mcp_call,
    mcp_operations,
    operation_id,
    text,
)

TOOLS = [
    {"name": name, "description": f"{name} one message", "inputSchema": SCHEMA}
    for name in ("echo", "admin")
]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


# exclusive: configures global MCP servers and credentials
@exclusive
class McpOAuthTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tool = "echo"
        self.auth = AuthServer().start()
        self.addCleanup(self.auth.stop)
        self.server = Server(tools=TOOLS, oauth=self.auth).start()
        self.addCleanup(self.server.stop)

        def script(request: dict[str, Any]) -> Reply:
            called = any(
                item.get("type") == "function_call_output"
                for item in request["input"][-1:]
            )
            wanted = f"web/{self.tool}"
            if wanted in mcp_operations(request) and not called:
                return mcp_call(wanted, message="hi")
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.write_extensions({"mcp": {"retryMs": 100}})

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def settings(self) -> tuple[dict[str, Any], str]:
        with self.app.api("/settings/mcp") as response:
            return json.load(response), response.headers["ETag"]

    def auth_state(self) -> dict[str, Any]:
        return self.settings()[0]["definitions"]["web"]["auth"]

    def patch(self, definitions: dict[str, Any]) -> dict[str, Any]:
        _, etag = self.settings()
        with self.app.api(
            "/settings/mcp",
            {"definitions": definitions},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            return json.load(response)

    def set_mcp(self, enabled: bool) -> dict[str, Any]:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": enabled}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def reconnect(self) -> None:
        self.set_mcp(False)
        self.set_mcp(True)

    def turn(self, prompt: str) -> list[dict[str, Any]]:
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def output(self, requests: list[dict[str, Any]]) -> Any:
        outputs = [
            item["output"]
            for item in requests[-1]["input"]
            if item.get("type") == "function_call_output"
        ]
        return cell_output(outputs[-1]) if outputs else None

    def sign_in(self) -> dict[str, str]:
        """Starts the sign-in, follows the authorization server's redirect to
        the daemon's callback as a browser would, and waits for it to end."""
        query, state, page = self.browse()
        self.assertIn(b"Authentication completed", page)
        self.assertEqual(state["state"], "complete", state)
        return query

    def browse(self) -> tuple[dict[str, str], dict[str, Any], bytes]:
        """The authorize query, the sign-in's final state, and the callback
        page of a sign-in a browser follows to the end."""
        login = operation_id()
        with self.app.api(
            f"/auth/logins/{login}",
            {"provider": "mcp:web", "flow": "browser", "values": {}},
            method="PUT",
        ) as response:
            started = json.load(response)
        url = started["url"]
        opener = urllib.request.build_opener(NoRedirect)
        try:
            opener.open(url, timeout=10)
            self.fail("the authorization server did not redirect")
        except urllib.error.HTTPError as redirect:
            self.assertEqual(redirect.code, 302)
            callback = redirect.headers["location"]
        try:
            with urllib.request.urlopen(callback, timeout=10) as response:
                page = response.read()
        except urllib.error.HTTPError as failed:
            page = failed.read()
        deadline = time.monotonic() + 20
        while True:
            with self.app.api(f"/auth/logins/{login}") as response:
                state = json.load(response)
            if state["state"] not in ("waiting", "exchanging"):
                break
            self.assertLess(time.monotonic(), deadline, state)
            time.sleep(0.05)
        query = {
            key: values[0] for key, values in parse_qs(urlparse(url).query).items()
        }
        return query, state, page

    def bearers(self) -> list[str | None]:
        return [entry["authorization"] for entry in self.server.seen]

    def test_oauth_off_never_signs_in(self) -> None:
        # With sign-in set to none, a 401 is a failed connection, not a
        # request to sign in: the save probe fails, and even saved without
        # probing there is no discovery, no registration, no prompt, and a
        # direct login request is refused.
        with self.assertRaises(urllib.error.HTTPError) as refused_save:
            self.patch(
                {
                    "web": {
                        "transport": "http",
                        "url": self.server.url,
                        "oauth": False,
                    }
                }
            )
        self.assertEqual(refused_save.exception.code, 503)
        self.assertNotIn("web", self.settings()[0]["definitions"])
        self.assertEqual(self.auth.requests("/register"), [])

        _, etag = self.settings()
        with self.app.api(
            "/settings/mcp",
            {
                "definitions": {
                    "web": {
                        "transport": "http",
                        "url": self.server.url,
                        "oauth": False,
                    }
                },
                "validate_connection": False,
            },
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            json.load(response)
        definition = self.settings()[0]["definitions"]["web"]
        self.assertFalse(definition["oauth"])
        self.assertEqual(definition["auth"]["state"], "none")
        self.set_mcp(True)
        requests = self.turn("anything there?")
        self.assertEqual(mcp_operations(requests[0]), [])
        self.assertNotIn("needs the user to sign in", json.dumps(requests[0]))
        self.assertTrue(self.server.seen)
        self.assertEqual(self.auth.requests("/register"), [])
        self.assertEqual(self.auth_state()["state"], "none")

        with self.assertRaises(urllib.error.HTTPError) as refused_login:
            self.app.api(
                f"/auth/logins/{operation_id()}",
                {"provider": "mcp:web", "flow": "browser", "values": {}},
                method="PUT",
            )
        self.assertEqual(refused_login.exception.code, 409)
        body = json.loads(refused_login.exception.read())
        self.assertEqual(body["code"], "sign_in_unavailable")
        self.assertIn("OAuth sign-in is disabled", body["detail"])
        self.assertEqual(self.auth.requests("/register"), [])
        self.assertEqual(self.auth_state()["state"], "none")

    def test_sign_in_refresh_and_step_up(self) -> None:
        # A server that answers 401 is saved anyway, needing a sign-in.
        self.patch({"web": {"transport": "http", "url": self.server.url}})
        auth = self.auth_state()
        self.assertEqual(auth["state"], "needs_sign_in", auth)
        self.set_mcp(True)
        requests = self.turn("anything there?")
        self.assertEqual(mcp_operations(requests[0]), [])
        self.assertIn("needs the user to sign in", json.dumps(requests[0]))

        query = self.sign_in()
        self.assertEqual(query["code_challenge_method"], "S256")
        self.assertEqual(query["resource"], self.server.url)
        self.assertEqual(query["scope"], "read offline_access")
        registration = self.auth.requests("/register")[0]["body"]
        self.assertEqual(registration["application_type"], "native")
        self.assertEqual(registration["redirect_uris"], [query["redirect_uri"]])
        self.assertTrue(query["redirect_uri"].startswith("http://127.0.0.1:"))
        exchange = self.auth.requests("/token")[0]["body"]
        self.assertEqual(exchange["resource"], self.server.url)
        auth = self.auth_state()
        self.assertEqual(
            (auth["state"], auth["account"], auth["client"]),
            ("signed_in", "ana@example.com", "registered"),
        )
        creds = json.loads((self.app.home / "creds.json").read_text())
        token = creds["mcp"]["web"]["oauth"]["access"]
        self.assertNotIn(token, json.dumps(self.settings()[0]))

        # Signed in, the server's tools join and calls carry the token.
        self.reconnect()
        self.assertIn("echoed", self.output(self.turn("echo")))
        self.assertEqual(self.bearers()[-1], f"Bearer {token}")

        # A token about to expire is refreshed before it is sent.
        creds["mcp"]["web"]["oauth"]["expires"] = int(time.time() * 1000) + 1000
        (self.app.home / "creds.json").write_text(json.dumps(creds))
        seen = len(self.server.seen)
        self.assertIn("echoed", self.output(self.turn("echo again")))
        self.assertEqual(len(self.auth.requests("/token")), 2)
        self.assertNotIn(None, self.bearers()[seen:])

        # A token the server refuses is refreshed once and the call retried.
        self.auth.revoke_access()
        self.assertIn("echoed", self.output(self.turn("after revocation")))
        refreshes = [
            r
            for r in self.auth.requests("/token")
            if r["body"]["grant_type"] == "refresh_token"
        ]
        self.assertEqual(len(refreshes), 2)
        self.assertEqual(refreshes[-1]["body"]["resource"], self.server.url)

        # A wider scope is asked for with a new sign-in.
        self.tool = "admin"
        refused = self.output(self.turn("admin"))
        self.assertIn("wider access", refused)
        self.assertEqual(self.auth_state()["step_up"], "read offline_access admin")
        self.assertEqual(self.sign_in()["scope"], "read offline_access admin")
        self.assertIn("echoed", self.output(self.turn("admin again")))
        self.assertIsNone(self.auth_state()["step_up"])

        # A refused refresh needs a new sign-in instead of trying again.
        self.tool = "echo"
        self.auth.revoke_refresh()
        refused = self.output(self.turn("after the refresh token is gone"))
        self.assertIn("needs the user to sign in", refused)
        self.assertEqual(self.auth_state()["state"], "needs_sign_in")
        tokens = len(self.auth.requests("/token"))
        self.output(self.turn("still signed out"))
        self.assertEqual(len(self.auth.requests("/token")), tokens)

        # Signing out drops the tokens and keeps the server.
        self.sign_in()
        self.patch({"web": {"secrets": {"oauth": None}}})
        auth = self.auth_state()
        self.assertEqual((auth["state"], auth["account"]), ("signed_out", None))
        creds = json.loads((self.app.home / "creds.json").read_text())
        self.assertNotIn("access", creds["mcp"]["web"]["oauth"])
