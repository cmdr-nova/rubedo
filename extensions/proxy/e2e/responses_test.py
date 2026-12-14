"""A conversation through the proxy's Responses route that names each turn's
previous response and sends only its new input, across a daemon restart: the
proxy keeps the chain on disk, so the third turn still reaches the upstream
with the first. The bytes on both hops are measured per turn: the peer's
requests stay the size of their new input, while the upstream hop still
carries the whole conversation (a chat completions upstream keeps none).

The request and stream shapes are checked in extensions/proxy/test
(responses_test); this checks what only the assembled daemon has: the table,
its survival across a restart, and the route's admission.
"""

import json
import sqlite3
import urllib.error
from contextlib import closing
from typing import Any

import pytest

from harness import Albedo, Provider, Reply, text

ROUTE = "/extensions/proxy/v1/responses"
TURNS = ["my name is ada", "what is my name?", "and spelled backwards?"]


def reply(request: dict[str, Any]) -> Reply:
    said = [m for m in request["messages"] if m["role"] == "user"]
    return text(f"reply {len(said)}")


def sent(response: Any) -> dict[str, Any]:
    return json.load(response)


def events(response: Any) -> list[dict[str, Any]]:
    """A stream's events, checking it numbered them."""
    seen = [
        json.loads(line[6:])
        for line in response.read().decode().splitlines()
        if line.startswith("data: ")
    ]
    assert [event["sequence_number"] for event in seen] == list(range(len(seen)))
    return seen


def streamed(response: Any) -> dict[str, Any]:
    """The response a stream ends with."""
    ended = events(response)[-1]
    assert ended["type"] == "response.completed", ended
    return ended["response"]


def test_a_chain_continues_across_a_restart_from_new_input_only() -> None:
    with Provider(reply) as provider:
        profile = f"chat-{provider.route}"
        profiles = {
            profile: {
                "baseUrl": provider.url + "/v1",
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
        }
        with Albedo(provider, providers=profiles) as app:
            hops: list[tuple[int, int]] = []
            previous = None
            for turn, said in enumerate(TURNS):
                if turn == 2:
                    app.restart()
                body = {
                    "model": profile,
                    "input": said,
                    "stream": turn == 1,
                    "instructions": "be brief",
                    **({"previous_response_id": previous} if previous else {}),
                }
                payload = json.dumps(body).encode()
                # Only what is new crosses the peer's hop.
                assert not any(earlier.encode() in payload for earlier in TURNS[:turn])
                with app.api(ROUTE, payload) as response:
                    answer = streamed(response) if turn == 1 else sent(response)
                assert answer["status"] == "completed", answer
                assert answer["previous_response_id"] == previous
                assert answer["output"][-1]["content"][0]["text"] == f"reply {turn + 1}"
                previous = answer["id"]
                upstream = provider.requests[-1]
                hops.append(
                    (len(payload), len(json.dumps(upstream["request"]).encode()))
                )
                users = [
                    m["content"]
                    for m in upstream["request"]["messages"]
                    if m["role"] == "user"
                ]
                assert [
                    u if isinstance(u, str) else u[0]["text"] for u in users
                ] == TURNS[: turn + 1]
                assert upstream["request"]["messages"][0] == {
                    "role": "system",
                    "content": "be brief",
                }
            for turn, (peer, upstream) in enumerate(hops, 1):
                print(
                    f"turn {turn}: peer->proxy {peer} B, proxy->upstream {upstream} B"
                )
            # The upstream hop still carries the whole conversation each turn.
            assert hops[0][1] < hops[1][1] < hops[2][1]

            with pytest.raises(urllib.error.HTTPError) as caught:
                app.api(
                    ROUTE,
                    {
                        "model": profile,
                        "input": "hi",
                        "previous_response_id": "resp_gone",
                    },
                )
            assert caught.value.code == 400
            error = json.load(caught.value)["error"]
            assert error["code"] == "previous_response_not_found", error
            assert error["param"] == "previous_response_id"


def test_an_anthropic_upstream_continues_its_thread_from_new_input_only() -> None:
    """With a provider that keeps conversations, the upstream hop shrinks too:
    after the first turn the proxy continues the provider's thread with only
    the new message, and leaves out the system prompt and tools it holds."""
    with Provider(lambda _request: text("ok")) as provider:
        profile = f"anthropic-{provider.route}"
        profiles = {
            profile: {
                "extension": "anthropic-api",
                "baseUrl": provider.url + "/v1",
                "apiKey": "k",
                "model": "claude-fixture",
                "protocol": "chat_completions",
            },
        }
        with Albedo(provider, providers=profiles) as app:
            previous = None
            for turn, said in enumerate(TURNS):
                if turn == 2:
                    app.restart()
                body = {
                    "model": profile,
                    "input": said,
                    "instructions": "be brief",
                    **({"previous_response_id": previous} if previous else {}),
                }
                with app.api(ROUTE, body) as response:
                    previous = sent(response)["id"]
                upstream = provider.requests[-1]
                request = upstream["request"]
                print(
                    f"anthropic turn {turn + 1}: proxy->upstream "
                    f"{len(json.dumps(request).encode())} B, thread {request['thread']}"
                )
                assert (
                    "message-threads-2026-08-12"
                    in upstream["headers"]["anthropic-beta"]
                )
                if turn == 0:
                    assert request["thread"] == {"type": "create"}
                    assert "system" in request
                else:
                    assert request["thread"] == {
                        "type": "continue",
                        "previous_message_id": "msg_fixture",
                    }
                    assert "system" not in request
                    assert "tools" not in request
                    [message] = request["messages"]
                    assert message["role"] == "user"
                    assert said in json.dumps(message)


def test_a_response_the_proxy_could_not_store_fails() -> None:
    """A client that hears a stored response completed drops the history it
    would otherwise resend, so a response the store refused must not end as
    completed, streamed or not. One not asked to be stored still completes."""
    with Provider(reply) as provider:
        profile = f"chat-{provider.route}"
        profiles = {
            profile: {
                "baseUrl": provider.url + "/v1",
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
        }
        with Albedo(provider, providers=profiles) as app:
            with app.api(ROUTE, {"model": profile, "input": "hi"}) as response:
                assert sent(response)["status"] == "completed"
            database = sqlite3.connect(app.home / "albedo.sqlite", timeout=10)
            with closing(database) as db, db:
                db.execute(
                    "CREATE TRIGGER refuse BEFORE INSERT ON proxy_responses"
                    " BEGIN SELECT RAISE(ABORT, 'disk refused'); END"
                )

            with pytest.raises(urllib.error.HTTPError) as caught:
                app.api(ROUTE, {"model": profile, "input": "hi"})
            assert caught.value.code == 500
            error = json.load(caught.value)["error"]
            assert error["type"] == "server_error", error
            assert "disk refused" in error["message"], error

            body = {"model": profile, "input": "hi", "stream": True}
            with app.api(ROUTE, body) as response:
                seen = events(response)
            kinds = [event["type"] for event in seen]
            assert "response.completed" not in kinds, kinds
            assert kinds[-2:] == ["error", "response.failed"], kinds
            assert "disk refused" in seen[-2]["error"]["message"]
            assert seen[-1]["response"]["status"] == "failed"

            unstored = {"model": profile, "input": "hi", "store": False}
            with app.api(ROUTE, unstored) as response:
                assert sent(response)["status"] == "completed"
