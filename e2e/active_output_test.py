"""Text a crash cut off mid-generation is recovered from its spill file.

The provider pauses only after a responsive subscriber has observed its prefix,
so the crash lands while the actor holds a spilled prefix. Capture, leases,
eviction and spill bookkeeping are checked in process by
apps/albedo/test/albedo/observation/active_output_test.gleam and
apps/albedo/test/albedo/storage/active_output_store_test.gleam, and the
client's reader by test/harness/active_output_reader_test.py.
"""

import base64
import json
import threading
import time
import unittest
import urllib.parse
from collections.abc import Iterator
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    exclusive,
    operation_id,
    text,
    wait_until,
)
from inspect_support import Inspection


def delta(text: str, thinking: bool = False) -> dict[str, Any]:
    return {
        "id": "fixture",
        "choices": [
            {
                "index": 0,
                "delta": {"reasoning_content" if thinking else "content": text},
                "finish_reason": None,
            }
        ],
    }


def reference_text(app: Albedo, reference: dict[str, Any]) -> str:
    pieces = []
    token = None
    while True:
        url = urllib.parse.urlsplit(reference["url"])
        query = urllib.parse.parse_qs(url.query)
        if token is not None:
            query["next"] = [token]
        path = urllib.parse.urlunsplit(
            ("", "", url.path, urllib.parse.urlencode(query, doseq=True), "")
        )
        with app.api(path) as response:
            page = json.load(response)
        for part in page["parts"]:
            if part["field"] == reference["field"]:
                pieces.append(
                    base64.b64decode(part["text"])
                    if part["encoding"] == "base64"
                    else part["text"].encode()
                )
        token = page["next"]
        if token is None:
            return b"".join(pieces).decode()


def active_text(app: Albedo, descriptor: dict[str, Any]) -> str:
    return (
        descriptor["text"]
        if descriptor["text"] is not None
        else reference_text(app, descriptor["reference"])
    )


class ActiveOutputProbe:
    """Inspect actor memory or age a retired lease without advancing wall time."""

    def __init__(self, app: Albedo) -> None:
        self.inspection = Inspection(app, ROOT / "e2e/albedo_active_output_probe.erl")

    def call(self, function: str, *arguments: Any) -> Any:
        values = ",".join(f"<<{json.dumps(str(argument))}>>" for argument in arguments)
        return self.inspection.call_json(function, f"[{values}]")


class PausedOutput:
    """One scripted response, with an actor-observed barrier and cleanup release."""

    def __init__(
        self,
        test: unittest.TestCase,
        app: Albedo,
        provider: Provider,
        chunks: list[str],
        thinking: str = "",
        *,
        session: str | None = None,
    ) -> None:
        self.app, self.prefix, self.thinking = app, "".join(chunks), thinking
        self.suffix = "FINAL_SUFFIX"
        self.release, self.ready, self.observed = (threading.Event() for _ in range(3))
        self.events, self.errors, self.initial = [], [], None
        self.first_text_at = self.prefix_at = None
        test.addCleanup(self.release.set)

        def response() -> Iterator[dict[str, Any]]:
            if thinking:
                yield delta(thinking, True)
            for chunk in chunks:
                yield delta(chunk)
            if not self.release.wait(60):
                raise AssertionError("paused provider was not released")
            yield delta(self.suffix)
            yield {
                "id": "fixture",
                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
            }

        provider.script = lambda _: Reply("text", events=response())
        self.session = session or app.session()
        self.input_id = operation_id()

        def observe() -> None:
            text_chars = 0
            try:
                with app.api(
                    f"/sessions/{self.session}/events",
                    headers={"Accept": "text/event-stream"},
                ) as stream:
                    for line in stream:
                        if not line.startswith(b"data: "):
                            continue
                        batch = json.loads(line[6:])
                        if self.initial is None:
                            self.initial = batch
                            self.ready.set()
                        for event in batch["events"]:
                            self.events.append(event)
                            if event["type"] == "text" and not self.observed.is_set():
                                now = time.perf_counter()
                                self.first_text_at = self.first_text_at or now
                                part = event["data"]["text"]
                                if not self.prefix.startswith(part, text_chars):
                                    raise AssertionError(
                                        "streamed prefix differs at offset "
                                        f"{text_chars}"
                                    )
                                text_chars += len(part)
                                if text_chars == len(self.prefix):
                                    self.prefix_at = now
                                    self.observed.set()
                            if event["type"] == "turn_completed":
                                return
            except Exception as error:  # noqa: BLE001
                self.errors.append(error)
                self.ready.set()
                self.observed.set()

        self.thread = threading.Thread(target=observe, daemon=True)
        self.thread.start()
        test.assertTrue(self.ready.wait(10), "subscriber did not attach")
        app.api(
            f"/sessions/{self.session}/inputs/{self.input_id}",
            {"kind": "message", "text": "generate the fixture"},
            method="PUT",
        ).close()
        test.assertTrue(self.observed.wait(20), "actor did not emit complete prefix")
        test.assertFalse(self.errors)

    def snapshot(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}?tail=20") as response:
            return json.load(response)

    def finish(self, test: unittest.TestCase) -> None:
        self.release.set()
        self.app.idle(self.session)
        self.thread.join(10)
        test.assertFalse(self.thread.is_alive(), "subscriber did not see completion")
        test.assertFalse(self.errors)
        test.assertEqual(
            self.events[-1]["type"],
            "turn_completed",
            "stream ended before turn_completed",
        )


@exclusive
class ActiveOutputFailureTest(unittest.TestCase):
    def test_crashed_daemon_recovers_spilled_text_output(self) -> None:
        provider = Provider(lambda _: Reply("text", value="unused"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            prefix = "spilled crash prefix " * 4000
            paused = PausedOutput(self, app, provider, [prefix])
            wait_until(
                lambda: list((app.home / "active-output").glob("*.data")),
                10,
                "spill file was not created",
            )
            provider.script = lambda _: text("resumed reply")
            app.restart(crash=True)
            paused.release.set()
            app.idle(paused.session)
            history = app.history(paused.session)
            recovered = next(
                item
                for item in history["items"]
                if item["kind"] == "assistant" and not item["content_complete"]
            )
            ref = recovered["content"][0]["reference"]
            self.assertEqual(ref["bytes"], len(prefix.encode()))
            with app.api(ref["url"]) as response:
                body = json.load(response)
            self.assertIn("spilled crash prefix ", json.dumps(body))
            self.assertEqual(list((app.home / "active-output").glob("*.data")), [])
