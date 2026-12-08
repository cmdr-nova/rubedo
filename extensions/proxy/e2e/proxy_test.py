"""The OpenAI-compatible proxy through the assembled daemon: a client's streamed
chat completion reaches the profile it names, through the provider adapter,
and streams back as Chat Completions deltas.

The proxy's request projection, saved turns, efforts and audio are checked in
extensions/proxy/test (chat_test, stream_test), and who ingress admits to it
in admission_test there.
"""

import json
import urllib.request
from http.client import HTTPResponse
from typing import Any

from harness import Albedo, Provider, Reply

TOOLS = [
    {"type": "function", "function": {"name": "bash", "parameters": {"type": "object"}}}
]
OPENING = [
    {"role": "system", "content": "be brief"},
    {"role": "user", "content": "list files"},
]
CALL = {
    "id": "call-1",
    "type": "function",
    "function": {"name": "bash", "arguments": '{"command":"ls"}'},
}


def fixture(_request: dict[str, Any]) -> Reply:
    deltas: list[tuple[dict[str, Any], str | None]] = [
        ({"role": "assistant", "reasoning_content": "hmm"}, None),
        ({"content": "hel"}, None),
        (
            {
                "tool_calls": [
                    {
                        "index": 0,
                        **CALL,
                        "function": {"name": "bash", "arguments": '{"command":'},
                    }
                ]
            },
            None,
        ),
        ({"tool_calls": [{"index": 0, "function": {"arguments": '"ls"}'}}]}, None),
        ({}, "tool_calls"),
    ]
    events = [
        {
            "id": "c",
            "choices": [{"index": 0, "delta": delta, "finish_reason": reason}],
            **(
                {"usage": {"prompt_tokens": 7, "completion_tokens": 3}}
                if reason == "tool_calls"
                else {}
            ),
        }
        for delta, reason in deltas
    ]
    return Reply("raw", events=events)


def accumulate_calls(deltas: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """The tool calls a client builds from streamed deltas: each index's first
    fragment names the call, and later ones add to its arguments."""
    calls: dict[int, dict[str, Any]] = {}
    for delta in deltas:
        for fragment in delta.get("tool_calls", []):
            call = calls.get(fragment["index"])
            if call is None:
                assert {"id", "type", "function"} <= fragment.keys(), fragment
                calls[fragment["index"]] = {
                    "id": fragment["id"],
                    "type": fragment["type"],
                    "function": dict(fragment["function"]),
                }
            else:
                assert "id" not in fragment, fragment
                call["function"]["arguments"] += fragment["function"]["arguments"]
    assert sorted(calls) == list(range(len(calls))), calls
    return [calls[index] for index in sorted(calls)]


def post(app: Albedo, body: dict[str, Any]) -> HTTPResponse:
    request = urllib.request.Request(  # noqa: S310
        app.base + "/extensions/proxy/v1/chat/completions",
        json.dumps(body).encode(),
        {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + app.connection["token"],
        },
    )
    return urllib.request.urlopen(request, timeout=30)  # noqa: S310


def last_sent(provider: Provider) -> tuple[str, dict[str, Any]]:
    record = provider.requests[-1]
    return record["path"], record["request"]


def test_streamed_chat_deltas_usage_and_provider_routing() -> None:
    with Provider(fixture) as provider:
        chat = f"chat-{provider.route}"
        profiles = {
            chat: {
                "baseUrl": provider.url + "/v1",
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
        }
        with Albedo(provider, providers=profiles) as app:
            with post(
                app,
                {
                    "model": chat,
                    "messages": OPENING,
                    "tools": TOOLS,
                    "stream": True,
                    "stream_options": {"include_usage": True},
                },
            ) as response:
                assert response.headers["content-type"].startswith("text/event-stream")
                lines = [
                    line[6:]
                    for line in response.read().decode().splitlines()
                    if line.startswith("data: ")
                ]
            assert lines[-1] == "[DONE]"
            stream = [json.loads(line) for line in lines[:-1]]
            deltas = [
                event["choices"][0]["delta"] for event in stream if event["choices"]
            ]
            assert deltas[0]["role"] == "assistant"
            assert "".join(delta.get("content", "") for delta in deltas) == "hel"
            assert (
                "".join(delta.get("reasoning_content", "") for delta in deltas) == "hmm"
            )
            [call] = accumulate_calls(deltas)
            assert call["id"].startswith("call-1__albedo__")
            assert call["function"] == CALL["function"]
            assert [
                event["choices"][0]["finish_reason"]
                for event in stream
                if event["choices"]
            ][-1] == "tool_calls"
            assert stream[-1]["usage"]["prompt_tokens"] == 7
            assert stream[-1]["choices"] == []
            assert all(event["model"] == chat for event in stream)
            path, sent = last_sent(provider)
            assert path.endswith("/v1/chat/completions"), path
            assert sent["model"] == "m-chat"
            assert sent["messages"][0] == OPENING[0]
