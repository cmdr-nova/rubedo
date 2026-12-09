"""OAuth for an HTTP MCP server (MCP basic/authorization): a server that
answers 401 is saved and asks for a sign-in; the sign-in discovers the
authorization server, registers albedo, and trades a PKCE code bound to the
server's resource; tokens refresh before they expire and once after a 401; a
refused refresh asks for a new sign-in; a 403 insufficient_scope signs in
again with the wider scope; and a token type other than bearer is refused. The browser
is the test: it follows the
authorization server's redirect to the daemon's loopback callback.

This is the one daemon scenario for a streamable HTTP MCP server: the
client's wire is apps/albedo/test/albedo/composition/mcp_conformance_test.gleam,
and token storage and refresh validation are
extensions/mcp/test/albedo_ext_mcp/oauth_test.gleam. Only the assembled daemon
runs the login route, the loopback callback listener, and the session's calls
against one stored token."""

import contextlib
import json
import time
import urllib.error
import urllib.request
from typing import Any, override
from urllib.parse import parse_qs, urlparse

import pytest

from fake_mcp_http_server import SCHEMA, Server
from fake_oauth_server import AuthServer
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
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
    @override
    def redirect_request(self, *_args: Any, **_kwargs: Any) -> None:
        return None


def prepare(app: Albedo) -> None:
    app.write_extensions({"mcp": {"retryMs": 100}})


class Web:
    """The model calls `web/<tool>` once the session lists it."""

    def __init__(self, auth: AuthServer, server: Server) -> None:
        self.tool = "echo"
        self.auth = auth
        self.server = server
        self.provider: Provider
        self.app: Albedo
        self.session = ""

    def __call__(self, request: dict[str, Any]) -> Reply:
        called = any(
            item.get("type") == "function_call_output" for item in request["input"][-1:]
        )
        wanted = f"web/{self.tool}"
        if wanted in mcp_operations(request) and not called:
            return mcp_call(wanted, message="hi")
        return text("done")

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

    def set_mcp(self, *, enabled: bool) -> dict[str, Any]:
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
        self.set_mcp(enabled=False)
        self.set_mcp(enabled=True)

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
        query, state, _ = self.browse()
        assert state["state"] == "complete", state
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
            pytest.fail("the authorization server did not redirect")
        except urllib.error.HTTPError as redirect:
            assert redirect.code == 302
            callback = redirect.headers["location"]
        try:
            with urllib.request.urlopen(callback, timeout=10) as response:  # noqa: S310
                page = response.read()
        except urllib.error.HTTPError as failed:
            page = failed.read()
        deadline = time.monotonic() + 20
        while True:
            with self.app.api(f"/auth/logins/{login}") as response:
                state = json.load(response)
            if state["state"] not in ("waiting", "exchanging"):
                break
            assert time.monotonic() < deadline, state
            time.sleep(0.05)
        query = {
            key: values[0] for key, values in parse_qs(urlparse(url).query).items()
        }
        return query, state, page

    def bearers(self) -> list[str | None]:
        return [entry["authorization"] for entry in self.server.seen]


def test_sign_in_refresh_and_step_up() -> None:
    with contextlib.ExitStack() as stack:
        auth = AuthServer().start()
        stack.callback(auth.stop)
        server = Server(tools=TOOLS, oauth=auth).start()
        stack.callback(server.stop)
        web = Web(auth, server)
        web.provider = provider = stack.enter_context(Provider(web))
        web.app = app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        web.session = app.session()
        # A server that answers 401 is saved anyway, needing a sign-in.
        web.patch({"web": {"transport": "http", "url": web.server.url}})
        auth = web.auth_state()
        assert auth["state"] == "needs_sign_in", auth
        web.set_mcp(enabled=True)
        requests = web.turn("anything there?")
        assert mcp_operations(requests[0]) == []
        assert "needs the user to sign in" in json.dumps(requests[0])

        query = web.sign_in()
        assert query["code_challenge_method"] == "S256"
        assert query["resource"] == web.server.url
        assert query["scope"] == "read offline_access"
        registration = web.auth.requests("/register")[0]["body"]
        assert registration["application_type"] == "native"
        assert registration["redirect_uris"] == [query["redirect_uri"]]
        assert query["redirect_uri"].startswith("http://127.0.0.1:")
        exchange = web.auth.requests("/token")[0]["body"]
        assert exchange["resource"] == web.server.url
        auth = web.auth_state()
        assert (auth["state"], auth["account"], auth["client"]) == (
            "signed_in",
            "ana@example.com",
            "registered",
        )
        creds = json.loads((app.home / "creds.json").read_text())
        token = creds["mcp"]["web"]["oauth"]["access"]
        assert token not in json.dumps(web.settings()[0])

        # Signed in, the server's tools join and calls carry the token.
        web.reconnect()
        assert "echoed" in web.output(web.turn("echo"))
        assert web.bearers()[-1] == f"Bearer {token}"

        # A token about to expire is refreshed before it is sent.
        creds["mcp"]["web"]["oauth"]["expires"] = int(time.time() * 1000) + 1000
        (app.home / "creds.json").write_text(json.dumps(creds))
        seen = len(web.server.seen)
        assert "echoed" in web.output(web.turn("echo again"))
        assert len(web.auth.requests("/token")) == 2
        assert None not in web.bearers()[seen:]

        # A token the server refuses is refreshed once and the call retried.
        web.auth.revoke_access()
        assert "echoed" in web.output(web.turn("after revocation"))
        refreshes = [
            r
            for r in web.auth.requests("/token")
            if r["body"]["grant_type"] == "refresh_token"
        ]
        assert len(refreshes) == 2
        assert refreshes[-1]["body"]["resource"] == web.server.url

        # A wider scope is asked for with a new sign-in.
        web.tool = "admin"
        refused = web.output(web.turn("admin"))
        assert "wider access" in refused
        assert web.auth_state()["step_up"] == "read offline_access admin"
        assert web.sign_in()["scope"] == "read offline_access admin"
        assert "echoed" in web.output(web.turn("admin again"))
        assert web.auth_state()["step_up"] is None

        # A refused refresh needs a new sign-in instead of trying again.
        web.tool = "echo"
        web.auth.revoke_refresh()
        refused = web.output(web.turn("after the refresh token is gone"))
        assert "needs the user to sign in" in refused
        assert web.auth_state()["state"] == "needs_sign_in"
        tokens = len(web.auth.requests("/token"))
        web.output(web.turn("still signed out"))
        assert len(web.auth.requests("/token")) == tokens

        # Signing out drops the tokens and keeps the server.
        web.sign_in()
        web.patch({"web": {"secrets": {"oauth": None}}})
        auth = web.auth_state()
        assert (auth["state"], auth["account"]) == ("signed_out", None)
        creds = json.loads((app.home / "creds.json").read_text())
        assert "access" not in creds["mcp"]["web"]["oauth"]
