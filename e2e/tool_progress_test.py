"""Clients recover bounded live tool progress without reconstructing arguments."""

import json
import threading
import time
import unittest
import urllib.parse
from collections.abc import Callable, Iterator, Sequence
from typing import Any

from harness import Albedo, Provider, Reply, exclusive, text
from stream_replay_test import restart_actor


def tool_events(
    protocol: str,
    calls: Sequence[tuple[int, str, str]],
    ready: threading.Event,
    release: threading.Event,
    *,
    chunk_size: int = 7,
    complete: bool = True,
) -> Iterator[dict[str, Any]]:
    """Pause the actual provider after argument fragments, before execution."""
    arguments = {index: json.dumps({"code": code}) for index, _, code in calls}
    if protocol == "responses":
        yield {"type": "response.created", "response": {"id": "progress-response"}}
        for index, identity, _ in calls:
            yield {
                "type": "response.output_item.added",
                "output_index": index,
                "item": {
                    "id": f"item-{index}",
                    "type": "function_call",
                    "call_id": identity,
                    "name": "python",
                },
            }
    for offset in range(0, max(map(len, arguments.values())), chunk_size):
        for index, identity, _ in calls:
            fragment = arguments[index][offset : offset + chunk_size]
            if not fragment:
                continue
            if protocol == "responses":
                yield {
                    "type": "response.function_call_arguments.delta",
                    "output_index": index,
                    "delta": fragment,
                }
            else:
                call = {"index": index, "function": {"arguments": fragment}}
                if offset == 0:
                    call.update(
                        id=identity,
                        type="function",
                        function={"name": "python", "arguments": fragment},
                    )
                yield {
                    "id": "progress-response",
                    "choices": [
                        {
                            "index": 0,
                            "delta": {"tool_calls": [call]},
                            "finish_reason": None,
                        }
                    ],
                }
    ready.set()
    if not release.wait(30):
        raise AssertionError("test did not release the provider")
    if not complete:
        raise ConnectionResetError("scripted provider stream ended before completion")
    if protocol == "responses":
        output = [
            {"id": f"gap-{index}", "type": "reasoning", "summary": []}
            for index in range(max(arguments) + 1)
        ]
        for index, identity, _ in calls:
            output[index] = {
                "id": f"item-{index}",
                "type": "function_call",
                "call_id": identity,
                "name": "python",
                "arguments": arguments[index],
                "status": "completed",
            }
        yield {
            "type": "response.completed",
            "response": {
                "id": "progress-response",
                "status": "completed",
                "output": output,
                "usage": {"input_tokens": 10, "output_tokens": 20},
            },
        }
    else:
        yield {
            "id": "progress-response",
            "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
        }


def current_progress(
    app: Albedo, session: str, predicate: Callable[[Any], object]
) -> dict[str, Any]:
    deadline = time.monotonic() + 20
    page = None
    while time.monotonic() < deadline:
        page = app.stream_page(session)
        if predicate(page["snapshot"]["current_progress"]):
            return page
        time.sleep(0.01)
    raise AssertionError(f"live progress did not reach the provider barrier: {page}")


class ToolProgressTests(unittest.TestCase):
    def gated_reply(
        self, calls: Sequence[tuple[int, str, str]], **options: Any
    ) -> tuple[Reply, threading.Event, threading.Event]:
        ready, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        reply = Reply(
            "python",
            events=tool_events("responses", calls, ready, release, **options),
        )
        return reply, ready, release

    def assert_bounds(self, progress: dict[str, Any]) -> None:
        self.assertLessEqual(
            len(
                json.dumps(
                    {
                        "type": "tool_progress",
                        "sequence": 1,
                        "data": {"progress": progress},
                    }
                ).encode()
            ),
            8192,
        )
        self.assertLessEqual(len(progress["name"].encode()), 100)
        if "preview" in progress:
            self.assertGreaterEqual(progress["preview"]["offset_scalars"], 0)
            self.assertLessEqual(len(progress["preview"]["text"]), 512)
            self.assertLessEqual(len(progress["preview"]["text"].encode()), 2048)

    def durable_arguments(
        self, app: Albedo, session: str, tool_call_id: str
    ) -> dict[str, Any]:
        [entry] = [
            entry
            for entry in app.history(session)["items"]
            if entry["kind"] == "tool_call"
            and entry["tool"]["tool_call_id"] == tool_call_id
        ]
        [part] = [
            part
            for part in entry["content"]
            if part.get("field") == "arguments"
            or part.get("reference", {}).get("field") == "arguments"
        ]
        if part["kind"] == "json":
            return part["value"]
        reference = part["reference"]
        pieces, offset, token = [], 0, None
        for _ in range(100):
            path = reference["url"]
            if token is not None:
                path += "?" + urllib.parse.urlencode({"next": token})
            with app.api(path) as response:
                page = json.load(response)
            for chunk in page["parts"]:
                if chunk["field"] != "arguments":
                    continue
                self.assertEqual(chunk["encoding"], "utf8")
                self.assertEqual(chunk["offset_bytes"], offset)
                pieces.append(chunk["text"])
                offset += len(chunk["text"].encode())
            token = page["next"]
            if token is None:
                self.assertEqual(offset, reference["bytes"])
                return json.loads("".join(pieces))
        self.fail("durable tool arguments did not finish paging")

    def test_fragment_burst_flushes_latest_preview_without_more_provider_events(
        self,
    ) -> None:
        code = ("# " + "x" * 1000 + "\n") * 128 + "print('quiet provider')"
        reply, ready, release = self.gated_reply(
            [(0, "quiet-call", code)], chunk_size=64
        )
        provider = Provider(lambda _: [reply, text("done")])
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            before = app.stream_page(session)
            app.prompt(session, "pause after a burst of tiny fragments").close()
            self.assertTrue(ready.wait(30), "provider never reached its quiet barrier")
            snapshot = current_progress(
                app,
                session,
                lambda values: (
                    len(values) == 1
                    and values[0].get("preview", {}).get("text") == code[-512:]
                ),
            )
            # Reading a reset sees unflushed state and must not consume the
            # update owed to subscribers that already hold a replay cursor.
            deadline = time.monotonic() + 20
            while True:
                replay = app.stream_page(session, before)
                self.assertNotIn("reset", [event["type"] for event in replay["events"]])
                updates = [
                    event["data"]["progress"]
                    for event in replay["events"]
                    if event["type"] == "tool_progress"
                    and event["data"]["progress"] is not None
                ]
                if (
                    updates
                    and updates[-1].get("preview", {}).get("text") == code[-512:]
                ):
                    break
                if time.monotonic() >= deadline:
                    self.fail("the quiet provider's final preview was never published")
                time.sleep(0.01)
            self.assertEqual(updates[-1], snapshot["snapshot"]["current_progress"][0])
            release.set()
            app.idle(session)
            completion = app.stream_page(session, replay)["events"]
            running_seen = False
            for event in completion:
                if (
                    event["type"] == "tool_progress"
                    and event["data"]["progress"] is not None
                ):
                    phase = event["data"]["progress"]["phase"]
                    if phase == "running":
                        running_seen = True
                    elif running_seen:
                        self.fail(
                            "a delayed generating preview followed tool execution"
                        )
            self.assertTrue(running_seen, "running transition was not delivered")
            [result] = [event for event in completion if event["type"] == "tool"]
            self.assertFalse(result["data"]["content_complete"])
            self.assertIsNotNone(result["data"]["reference"])
            self.assertEqual(
                self.durable_arguments(app, session, "quiet-call")["code"], code
            )

    def test_retry_discards_failed_attempt_progress_before_reusing_output_index(
        self,
    ) -> None:
        failed, first_ready, first_release = self.gated_reply(
            [(0, "discarded", "print('old attempt')")], complete=False
        )
        succeeding, second_ready, second_release = self.gated_reply(
            [(0, "accepted", "print('new attempt')")]
        )
        provider = Provider(lambda _: [failed, succeeding, text("done")])
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            before = app.stream_page(session)
            app.prompt(session, "retry the provider").close()
            self.assertTrue(first_ready.wait(20))
            old = current_progress(app, session, lambda values: len(values) == 1)
            first_release.set()
            self.assertTrue(second_ready.wait(20))
            new = current_progress(
                app,
                session,
                lambda values: (
                    len(values) == 1
                    and values[0].get("preview", {}).get("text")
                    == "print('new attempt')"
                ),
            )
            self.assertNotEqual(
                new["snapshot"]["current_progress"][0]["call_id"],
                old["snapshot"]["current_progress"][0]["call_id"],
            )
            second_release.set()
            app.idle(session)
            results = [
                event
                for event in app.stream_page(session, before)["events"]
                if event["type"] == "tool"
            ]
            self.assertEqual(len(results), 1)
            self.assertEqual(
                results[0]["data"]["arguments"]["code"], "print('new attempt')"
            )
            self.assertEqual(
                app.stream_page(session)["snapshot"]["current_progress"], []
            )

    def test_interrupt_clears_progress_and_prevents_delayed_execution(self) -> None:
        code = "from pathlib import Path\nPath('must-not-exist').write_text('bad')"
        reply, ready, release = self.gated_reply([(0, "cancelled", code)])
        provider = Provider(lambda _: [reply, text("later turn")])
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "pause before execution").close()
            self.assertTrue(ready.wait(20))
            current_progress(app, session, lambda values: len(values) == 1)
            with app.api(f"/sessions/{session}?tail=0") as response:
                session_state = json.load(response)
            app.api(
                f"/sessions/{session}/interrupt",
                {
                    "run_id": session_state["status"]["run_id"],
                    "through_input_order": session_state["input_order"],
                },
            ).close()
            release.set()
            app.idle(session)
            self.assertEqual(
                app.stream_page(session)["snapshot"]["current_progress"], []
            )
            self.assertFalse((app.workspace / "must-not-exist").exists())
            app.prompt(session, "continue with a clean turn").close()
            app.idle(session)
            self.assertEqual(
                app.stream_page(session)["snapshot"]["current_progress"], []
            )

    # exclusive: enables daemon inspection at startup and replaces a session actor
    @exclusive
    def test_replacement_actor_drops_old_live_progress(self) -> None:
        code = "from pathlib import Path\nPath('stale-call').write_text('bad')"
        reply, ready, release = self.gated_reply([(0, "stale-call", code)])
        provider = Provider(lambda _: [reply, text("clean turn")])
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.daemon.env.update(ALBEDO_INSPECT="1"),
        ) as app:
            session = app.session()
            app.prompt(session, "pause an old call").close()
            self.assertTrue(ready.wait(20))
            old = current_progress(app, session, lambda values: len(values) == 1)
            restart_actor(app, session)
            replacement = app.stream_page(session, old)
            self.assertNotEqual(replacement["generation"], old["generation"])
            self.assertEqual(replacement["events"][0]["type"], "reset")
            self.assertEqual(replacement["snapshot"]["current_progress"], [])
            release.set()
            app.prompt(session, "continue after replacement").close()
            app.idle(session)
            self.assertFalse((app.workspace / "stale-call").exists())
            self.assertEqual(
                app.stream_page(session)["snapshot"]["current_progress"], []
            )

    def test_late_attachment_restores_running_progress_until_result(self) -> None:
        code = (
            "from pathlib import Path\nimport asyncio\n"
            "Path('running-ready').write_text('ready')\n"
            "while not Path('finish-running').exists():\n"
            "    await asyncio.sleep(0.01)\n"
            "print('finished')"
        )
        reply, ready, release = self.gated_reply([(0, "running-call", code)])
        provider = Provider(lambda _: [reply, text("done")])
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "hold a running call").close()
            self.assertTrue(ready.wait(20))
            generating = current_progress(app, session, lambda values: len(values) == 1)
            release.set()
            finished = app.workspace / "finish-running"
            try:
                deadline = time.monotonic() + 20
                while not (app.workspace / "running-ready").exists():
                    if time.monotonic() >= deadline:
                        self.fail("the kernel did not reach the running barrier")
                    time.sleep(0.01)
                snapshot = current_progress(
                    app,
                    session,
                    lambda values: len(values) == 1 and values[0]["phase"] == "running",
                )
                [progress] = snapshot["snapshot"]["current_progress"]
                self.assertEqual(
                    progress["call_id"],
                    generating["snapshot"]["current_progress"][0]["call_id"],
                )
                self.assertEqual(progress["tool_call_id"], "running-call")
                self.assert_bounds(progress)
                self.assertEqual(
                    app.stream_page(session, tail=1)["snapshot"]["current_progress"],
                    [progress],
                )
            finally:
                finished.write_text("finish")
            app.idle(session)
            self.assertEqual(
                app.stream_page(session)["snapshot"]["current_progress"], []
            )

    # exclusive: enables the daemon inspection endpoint before startup
