"""OpenAI-compatible proxy enablement, model routing, streaming, and state
projection."""

import base64
import io
import json
import threading
import unittest
import urllib.error
import urllib.request
import wave
from collections.abc import Iterator
from http.client import HTTPResponse
from typing import Any

from daemon_test import delayed_request, refused_request
from harness import Albedo, Provider, Reply, exclusive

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
HISTORY = OPENING + [
    {"role": "assistant", "content": "hel", "tool_calls": [CALL]},
    {"role": "tool", "tool_call_id": "call-1", "content": "a.txt"},
]


def fixture(request: dict[str, Any]) -> Reply:
    if "messages" in request:
        if request["messages"][-1]["role"] == "tool":
            deltas: list[tuple[dict[str, Any], str | None]] = [
                ({"role": "assistant", "content": "ran it"}, None),
                ({}, "stop"),
            ]
        else:
            deltas = [
                ({"role": "assistant", "reasoning_content": "hmm"}, None),
                ({"content": "hel"}, None),
                (
                    {
                        "tool_calls": [
                            {
                                "index": 0,
                                **CALL,
                                "function": {
                                    "name": "bash",
                                    "arguments": '{"command":',
                                },
                            }
                        ]
                    },
                    None,
                ),
                (
                    {"tool_calls": [{"index": 0, "function": {"arguments": '"ls"}'}}]},
                    None,
                ),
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
    else:
        last = request["input"][-1]
        if last.get("role") == "user" and last.get("content") == "call a tool":
            output = [
                {
                    "type": "reasoning",
                    "id": "rs_1",
                    "summary": [],
                    "encrypted_content": "sealed-reasoning",
                },
                {
                    "type": "function_call",
                    "id": "fc_1",
                    "call_id": "call_r1",
                    "name": "bash",
                    "arguments": '{"command":"ls"}',
                    "status": "completed",
                },
            ]
        else:
            output = [
                {
                    "type": "message",
                    "role": "assistant",
                    "status": "completed",
                    "content": [
                        {"type": "output_text", "text": "done", "annotations": []}
                    ],
                }
            ]
        events = [
            {
                "type": "response.completed",
                "response": {
                    "id": "r",
                    "status": "completed",
                    "output": output,
                    "usage": {"input_tokens": 5, "output_tokens": 1},
                },
            }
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


def read_event(response: HTTPResponse) -> Any:
    """The next SSE data payload of a streamed response."""
    while True:
        line = response.readline()
        if not line:
            raise AssertionError("stream ended")
        if line.startswith(b"data: "):
            data = line[6:].strip().decode()
            return data if data == "[DONE]" else json.loads(data)


class ProxyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(fixture)
        self.addCleanup(self.provider.close)
        endpoint = self.provider.url + "/v1"
        self.chat = f"chat-{self.provider.route}"
        self.resp = f"resp-{self.provider.route}"
        self.cx = f"cx-{self.provider.route}"
        self.broken = f"broken-{self.provider.route}"
        self.think = f"think-{self.provider.route}"
        self.hear = f"hear-{self.provider.route}"
        profiles = {
            self.chat: {
                "baseUrl": endpoint,
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
            self.resp: {
                "baseUrl": endpoint,
                "apiKey": "k",
                "model": "m-resp",
                "protocol": "responses",
            },
            self.cx: {
                "extension": "codex",
                "model": "gpt-saved",
                "protocol": "responses",
            },
            self.think: {
                "baseUrl": endpoint,
                "apiKey": "k",
                "model": "m-think",
                "protocol": "chat_completions",
            },
            self.hear: {
                "baseUrl": endpoint,
                "apiKey": "k",
                "model": "m-hear",
                "protocol": "chat_completions",
            },
            self.broken: {"model": 3},
        }
        catalog = {
            "fixture-cloud": {
                "api": endpoint,
                "models": {
                    "m-think": {
                        "id": "m-think",
                        "reasoning_options": [
                            {"type": "effort", "values": ["none", "low", "high"]}
                        ],
                    },
                    "m-hear": {
                        "id": "m-hear",
                        "modalities": {"input": ["text", "audio"], "output": ["text"]},
                    },
                },
            }
        }

        def offline(app: Albedo) -> None:
            (app.home / "models.json").write_text(json.dumps(catalog))

        self.app = Albedo(self.provider, providers=profiles, prepare=offline)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.base = self.app.base + "/extensions/proxy/v1"

    def get_models(self) -> HTTPResponse:
        return urllib.request.urlopen(
            urllib.request.Request(
                self.base + "/models",
                headers={"Authorization": "Bearer " + self.app.connection["token"]},
            ),
            timeout=10,
        )

    def enable(self) -> None:
        self.app.write_extensions({"enabled": {"proxy": True}})

    def post(
        self, body: dict[str, Any], *, headers: dict[str, str] | None = None
    ) -> HTTPResponse:
        request = urllib.request.Request(
            self.base + "/chat/completions",
            json.dumps(body).encode(),
            {
                "Content-Type": "application/json",
                "Authorization": "Bearer " + self.app.connection["token"],
                **(headers or {}),
            },
        )
        return urllib.request.urlopen(request, timeout=30)

    def sent(self) -> tuple[str, dict[str, Any]]:
        record = self.provider.requests[-1]
        return record["path"], record["request"]

    # exclusive: toggles the global proxy gateway enablement
    @exclusive
    def test_enablement_listing_and_profile_errors(self) -> None:
        self.app.write_extensions({"enabled": {"proxy": False}})
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.get_models()
        self.assertEqual(rejected.exception.code, 404)
        self.enable()
        with self.get_models() as response:
            listing = json.load(response)
        self.assertTrue(
            {f"{self.chat}/m-chat", f"{self.resp}/m-resp", f"{self.cx}/gpt-saved"}
            <= {model["id"] for model in listing["data"]}
        )
        self.assertIn(self.broken, [error["profile"] for error in listing["errors"]])
        with self.post(
            {
                "model": f"{self.chat}/unlisted",
                "messages": [{"role": "user", "content": "hi"}],
            }
        ) as response:
            self.assertEqual(json.load(response)["model"], f"{self.chat}/unlisted")
        self.assertEqual(self.sent()[1]["model"], "unlisted")
        self.assertEqual(self.provider.requests[-1]["authorization"], "Bearer k")
        for model in (self.broken, f"{self.cx}/gpt-saved"):
            with (
                self.subTest(model=model),
                self.assertRaises(urllib.error.HTTPError) as rejected,
            ):
                self.post(
                    {"model": model, "messages": [{"role": "user", "content": "hi"}]}
                )
            self.assertEqual(rejected.exception.code, 400)
            self.assertIn("/login", json.load(rejected.exception)["error"]["message"])
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.post({}, headers={"Origin": "https://example.com"})
        self.assertEqual(rejected.exception.code, 403)
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.post({"model": "missing/x", "messages": OPENING})
        self.assertEqual(rejected.exception.code, 400)

    def test_ingress_limits_and_origin_refuse_before_provider_work(self) -> None:
        path = "/extensions/proxy/v1/chat/completions"
        for framing, expected_status, code in (
            ({"Transfer-Encoding": "identity"}, 400, "unsupported_transfer_encoding"),
            ({"Content-Length": "invalid"}, 400, "invalid_request"),
            ({"Content-Length": "32000001"}, 413, "request_body_too_large"),
        ):
            with self.subTest(framing=framing):
                status, headers, body = refused_request(
                    self.app,
                    path,
                    {
                        **framing,
                        "Authorization": "Bearer " + self.app.connection["token"],
                    },
                    method="POST",
                )
                self.assertEqual(status, expected_status)
                self.assertEqual(json.loads(body)["error"]["code"], code)
                status, _, _ = refused_request(
                    self.app,
                    path,
                    {
                        **framing,
                        "Origin": "https://attacker.example",
                        "Authorization": "Bearer " + self.app.connection["token"],
                    },
                    method="POST",
                )
                self.assertEqual(status, 403)
        self.assertFalse(self.provider.requests)

    def test_authentication_precedes_body_and_authenticated_unknown_routes_keep_connection_usable(  # noqa: E501
        self,
    ) -> None:
        for method, path, expected_status in (
            ("GET", "/extensions/proxy/v1/models", 401),
            ("GET", "/extensions/proxy/v1/missing", 401),
            ("POST", "/extensions/proxy/v1/missing", 401),
        ):
            with self.subTest(method=method, path=path):
                status, headers, _ = refused_request(
                    self.app, path, {"Content-Length": "2"}, method=method
                )
                self.assertEqual(status, expected_status)
                self.assertEqual(headers["www-authenticate"], "Bearer")
                if expected_status == 401:
                    self.assertEqual(
                        delayed_request(
                            self.app,
                            method,
                            path,
                            b"{}",
                            {"Authorization": "Bearer " + self.app.connection["token"]},
                        ),
                        (200 if path.endswith("/models") else 404, 200),
                    )

    @exclusive
    def test_anonymous_proxy_requires_explicit_operator_opt_in(self) -> None:
        self.enable()
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            urllib.request.urlopen(self.base + "/models", timeout=10)
        self.assertEqual(rejected.exception.code, 401)
        with self.get_models() as response:
            self.assertEqual(response.status, 200)
        previous = self.app.env.get("ALBEDO_PROXY_ALLOW_ANONYMOUS")
        try:
            self.app.env["ALBEDO_PROXY_ALLOW_ANONYMOUS"] = "1"
            self.app.restart()
            self.base = self.app.base + "/extensions/proxy/v1"
            with urllib.request.urlopen(self.base + "/models", timeout=10) as response:
                self.assertEqual(response.status, 200)
            for route in (
                "/server",
                "/extensions/work/items",
                "/extensions/proxy/v1/missing",
            ):
                with (
                    self.subTest(route=route),
                    self.assertRaises(urllib.error.HTTPError) as rejected,
                ):
                    urllib.request.urlopen(self.app.base + route, timeout=10)
                self.assertEqual(rejected.exception.code, 401)
        finally:
            if previous is None:
                self.app.env.pop("ALBEDO_PROXY_ALLOW_ANONYMOUS", None)
            else:
                self.app.env["ALBEDO_PROXY_ALLOW_ANONYMOUS"] = previous
            self.app.restart()
            self.base = self.app.base + "/extensions/proxy/v1"

    def get_model(self, id: str) -> HTTPResponse:
        return urllib.request.urlopen(
            urllib.request.Request(
                self.base + "/models/" + id,
                headers={"Authorization": "Bearer " + self.app.connection["token"]},
            ),
            timeout=10,
        )

    def test_listing_and_lookup_name_each_models_efforts(self) -> None:
        with self.get_models() as response:
            listed = {model["id"]: model for model in json.load(response)["data"]}
        think = listed[f"{self.think}/m-think"]
        self.assertEqual(think["efforts"], ["none", "low", "high"])
        self.assertEqual(listed[f"{self.chat}/m-chat"]["efforts"], [])
        for id in (f"{self.think}/m-think", f"{self.think}%2Fm-think", self.think):
            with self.subTest(id=id), self.get_model(id) as response:
                self.assertEqual(json.load(response), think)
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.get_model("missing/m-think")
        self.assertEqual(rejected.exception.code, 404)
        self.assertIn(
            "unknown model", json.load(rejected.exception)["error"]["message"]
        )

    def test_client_disconnect_cancels_idle_upstream(self) -> None:
        disconnected = threading.Event()
        requested = threading.Event()

        def hang(_request: dict[str, Any]) -> Reply:
            requested.set()
            return Reply("raw", hang=True, disconnected=disconnected)

        self.provider.script = hang
        with self.post(
            {"model": self.chat, "messages": OPENING, "stream": True}
        ) as response:
            self.assertTrue(response.readline().startswith(b"data: "))
            self.assertTrue(requested.wait(10))
        self.assertTrue(disconnected.wait(10), "upstream socket stayed open")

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

    # exclusive: restarts the daemon to show the saved turn outlives it
    @exclusive
    def test_streamed_call_arguments_arrive_before_the_turn_ends_and_replay(
        self,
    ) -> None:
        self.enable()
        held = threading.Event()
        released = threading.Event()

        def stalled() -> Iterator[dict[str, Any]]:
            for chunk, reason in [
                ({"role": "assistant", "reasoning_content": "hmm"}, None),
                (
                    {
                        "tool_calls": [
                            {
                                "index": 0,
                                **CALL,
                                "function": {
                                    "name": "bash",
                                    "arguments": '{"command":',
                                },
                            }
                        ]
                    },
                    None,
                ),
            ]:
                yield {
                    "id": "c",
                    "choices": [{"index": 0, "delta": chunk, "finish_reason": reason}],
                }
            held.set()
            released.wait(20)
            for chunk, reason in [
                (
                    {"tool_calls": [{"index": 0, "function": {"arguments": '"ls"}'}}]},
                    None,
                ),
                ({}, "tool_calls"),
            ]:
                yield {
                    "id": "c",
                    "choices": [{"index": 0, "delta": chunk, "finish_reason": reason}],
                }

        self.provider.script = lambda request: (
            Reply("raw", events=stalled())
            if request["messages"][-1]["role"] == "user"
            else fixture(request)
        )
        with self.post(
            {"model": self.chat, "messages": OPENING, "tools": TOOLS, "stream": True}
        ) as response:
            early = []
            while (
                "".join(
                    fragment["function"].get("arguments", "")
                    for delta in early
                    for fragment in delta.get("tool_calls", [])
                )
                != '{"command":'
            ):
                early.append(read_event(response)["choices"][0]["delta"])
            # The provider has not finished: the call and its first fragment
            # reached the client while the turn was still open.
            self.assertTrue(held.is_set())
            self.assertFalse(released.is_set())
            [header] = accumulate_calls(early)
            released.set()
            rest = []
            while (event := read_event(response)) != "[DONE]":
                rest.extend(choice["delta"] for choice in event["choices"])
        [call] = accumulate_calls(early + rest)
        self.assertEqual(call["id"], header["id"])
        self.assertRegex(call["id"], r"^call-1__albedo__[0-9a-f]{32}$")
        self.assertEqual(call["function"], CALL["function"])
        echoed = OPENING + [
            {"role": "assistant", "content": None, "tool_calls": [call]},
            {"role": "tool", "tool_call_id": call["id"], "content": "a.txt"},
        ]
        for restart in (False, True):
            if restart:
                self.app.restart()
                self.base = self.app.base + "/extensions/proxy/v1"
            with self.subTest(restart=restart):
                with self.post(
                    {"model": self.chat, "messages": echoed, "tools": TOOLS}
                ) as response:
                    json.load(response)
                _, sent = self.sent()
                # The saved turn replays the reasoning the client never echoed.
                [assistant] = [m for m in sent["messages"] if m["role"] == "assistant"]
                self.assertEqual(assistant.get("reasoning_content"), "hmm")
                self.assertEqual(assistant["tool_calls"][0]["id"], "call-1")
                self.assertEqual(sent["messages"][-1]["tool_call_id"], "call-1")

    def test_audio_parts_reach_the_provider_as_input_audio(self) -> None:
        clip = io.BytesIO()
        with wave.open(clip, "wb") as out:
            out.setnchannels(1)
            out.setsampwidth(2)
            out.setframerate(8000)
            out.writeframes(b"\x00\x00" * 400)
        wav = base64.b64encode(clip.getvalue()).decode()
        with self.post(
            {
                "model": self.hear,
                "messages": [
                    {
                        "role": "user",
                        "content": [
                            {"type": "text", "text": "listen"},
                            {
                                "type": "input_audio",
                                "input_audio": {"data": wav, "format": "wav"},
                            },
                        ],
                    }
                ],
            }
        ) as response:
            json.load(response)
        _, sent = self.sent()
        parts = sent["messages"][-1]["content"]
        [audio] = [part for part in parts if part["type"] == "input_audio"]
        self.assertEqual(audio["input_audio"], {"data": wav, "format": "wav"})

    def test_response_state_round_trips_only_to_originating_profile(self) -> None:
        ask = [{"role": "user", "content": "call a tool"}]
        with self.post(
            {"model": self.resp, "messages": ask, "tools": TOOLS}
        ) as response:
            first = json.load(response)["choices"][0]["message"]
        [call] = first["tool_calls"]
        self.assertTrue(call["id"].startswith("call_r1__albedo__"))
        echoed = ask + [
            {"role": "assistant", "content": None, "tool_calls": [call]},
            {"role": "tool", "tool_call_id": call["id"], "content": "a.txt"},
        ]
        with self.post({"model": self.resp, "messages": echoed, "tools": TOOLS}):
            pass
        sent = self.sent()[1]
        self.assertEqual(
            sent["input"][1],
            {
                "type": "reasoning",
                "id": "rs_1",
                "summary": [],
                "encrypted_content": "sealed-reasoning",
            },
        )
        self.assertEqual(
            [sent["input"][index]["call_id"] for index in (2, 3)], ["call_r1"] * 2
        )
        with self.post({"model": self.chat, "messages": echoed, "tools": TOOLS}):
            pass
        path, sent = self.sent()
        self.assertTrue(path.endswith("/v1/chat/completions"), path)
        self.assertNotIn("sealed-reasoning", json.dumps(sent))
        self.assertEqual(sent["messages"][1]["tool_calls"][0]["id"], "call_r1")
        self.assertEqual(sent["messages"][2]["tool_call_id"], "call_r1")
