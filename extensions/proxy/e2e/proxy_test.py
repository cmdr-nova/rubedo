"""The OpenAI-compatible proxy through the assembled daemon: a client's streamed
chat completion reaches the profile it names, through the provider adapter,
and streams back as Chat Completions deltas.

The proxy's request projection, saved turns, efforts and audio are checked in
extensions/proxy/test (chat_test, stream_test), and who ingress admits to it
in admission_test there.
"""

import json
import unittest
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


class ProxyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(fixture)
        self.addCleanup(self.provider.close)
        self.chat = f"chat-{self.provider.route}"
        profiles = {
            self.chat: {
                "baseUrl": self.provider.url + "/v1",
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
        }
        self.app = Albedo(self.provider, providers=profiles)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.base = self.app.base + "/extensions/proxy/v1"

    def post(self, body: dict[str, Any]) -> HTTPResponse:
        request = urllib.request.Request(
            self.base + "/chat/completions",
            json.dumps(body).encode(),
            {
                "Content-Type": "application/json",
                "Authorization": "Bearer " + self.app.connection["token"],
            },
        )
        return urllib.request.urlopen(request, timeout=30)

    def sent(self) -> tuple[str, dict[str, Any]]:
        record = self.provider.requests[-1]
        return record["path"], record["request"]

    def test_streamed_chat_deltas_usage_and_provider_routing(self) -> None:
        with self.post(
            {
                "model": self.chat,
                "messages": OPENING,
                "tools": TOOLS,
                "stream": True,
                "stream_options": {"include_usage": True},
            }
        ) as response:
            self.assertTrue(
                response.headers["content-type"].startswith("text/event-stream")
            )
            lines = [
                line[6:]
                for line in response.read().decode().splitlines()
                if line.startswith("data: ")
            ]
        self.assertEqual(lines[-1], "[DONE]")
        stream = [json.loads(line) for line in lines[:-1]]
        deltas = [event["choices"][0]["delta"] for event in stream if event["choices"]]
        self.assertEqual(deltas[0]["role"], "assistant")
        self.assertEqual("".join(delta.get("content", "") for delta in deltas), "hel")
        self.assertEqual(
            "".join(delta.get("reasoning_content", "") for delta in deltas), "hmm"
        )
        [call] = accumulate_calls(deltas)
        self.assertTrue(call["id"].startswith("call-1__albedo__"))
        self.assertEqual(call["function"], CALL["function"])
        self.assertEqual(
            [
                event["choices"][0]["finish_reason"]
                for event in stream
                if event["choices"]
            ][-1],
            "tool_calls",
        )
        self.assertEqual(stream[-1]["usage"]["prompt_tokens"], 7)
        self.assertEqual(stream[-1]["choices"], [])
        self.assertTrue(all(event["model"] == self.chat for event in stream))
        path, sent = self.sent()
        self.assertTrue(path.endswith("/v1/chat/completions"), path)
        self.assertEqual(sent["model"], "m-chat")
        self.assertEqual(sent["messages"][0], OPENING[0])


if __name__ == "__main__":
    unittest.main()
