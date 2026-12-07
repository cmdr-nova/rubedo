"""Snapshots survive real actor eviction without retaining opaque replay binaries."""

import json
import os
import unittest
from pathlib import Path
from typing import Any

from harness import ROOT, Albedo, Provider, Reply, exclusive
from inspect_support import Inspection


# exclusive: enables daemon inspection and global rolling settings
@exclusive
class ContextRetentionTest(unittest.TestCase):
    @exclusive
    def test_eviction_releases_replay_while_inspection_survives(self) -> None:
        payload = "REPLAY_SENTINEL:" + "x" * (256 * 1024)
        reply = Reply(
            "raw",
            events=[
                {
                    "type": "response.completed",
                    "response": {
                        "id": "retention-response",
                        "status": "completed",
                        "output": [
                            {
                                "type": "reasoning",
                                "id": "retention-reasoning",
                                "summary": [],
                                "encrypted_content": payload,
                            },
                            {
                                "type": "message",
                                "role": "assistant",
                                "content": [{"type": "output_text", "text": "done"}],
                            },
                        ],
                        "usage": {"input_tokens": 31, "output_tokens": 2},
                    },
                }
            ],
        )
        provider = Provider(lambda _: reply)
        self.addCleanup(provider.close)

        def prepare(app: Albedo) -> None:
            app.daemon.env["ALBEDO_INSPECT"] = "1"
            app.write_extensions({"rolling": {"contextWindowTokens": 2_000_000}})

        with Albedo(provider, protocol="responses", prepare=prepare) as app:
            session = app.session()
            for prompt in ("first", "second"):
                app.prompt(session, prompt).close()
                app.idle(session)
            self.assertEqual(len(provider.requests), 2)
            self.assertTrue(
                any(
                    item.get("encrypted_content") == payload
                    for item in provider.requests[1]["request"]["input"]
                ),
                "second request lost opaque replay: "
                + json.dumps(
                    [
                        (item.get("type") or item.get("role"), len(json.dumps(item)))
                        for item in provider.requests[1]["request"]["input"]
                    ]
                )
                + " events="
                + json.dumps(
                    [entry["kind"] for entry in app.history(session)["items"]]
                ),
            )
            route = f"/sessions/{session}/context"

            def read(path: str) -> dict[str, Any]:
                with app.api(path) as response:
                    return json.load(response)

            self.assertEqual(read(route)["state"], "ready")
            # A model change at rest projects the transcript for the new
            # model, which loads it into the actor; turns alone leave it
            # unloaded, and an eviction would then have nothing to drop.
            # Changing back keeps it loaded and lets the session rebuild its
            # last request, which the inspection after eviction reads.
            model = read(f"/sessions/{session}/configuration")["model"]
            app.patch_session(session, {"model": "second"})
            app.patch_session(session, {"model": model})
            self.assertEqual(read(route)["state"], "ready")
            inspection = Inspection(
                app,
                ROOT / "e2e/albedo_context_retention_probe.erl",
            )
            measured = inspection.call_json(
                "actor_json", f"[<<{json.dumps(session)}>>]"
            )
            artifact = os.environ.get("ALBEDO_INSPECTOR_ARTIFACT")
            if artifact:
                Path(artifact).write_text(json.dumps(measured, indent=2) + "\n")
            # The actor held the transcript, replay included, before it was
            # evicted; otherwise the checks below would hold vacuously.
            self.assertTrue(measured["evicted"])
            self.assertGreaterEqual(
                measured["replay_backing_before_bytes"], len(payload)
            )
            self.assertTrue(measured["history_unloaded"])
            self.assertFalse(measured["replay_reachable"])
            self.assertLess(measured["actor_binary_bytes"], len(payload))
            # Text turns never open a kernel, so there is none to release.
            self.assertFalse(measured["kernel_released"])
            for key in (
                "history_readable",
                "context_cleared",
                "actor_stopped",
                "workers_terminated",
            ):
                self.assertTrue(measured[key], key)
            self.assertEqual(measured["replay_backing_binary_bytes"], 0)
            self.assertEqual(len(provider.requests), 2)
