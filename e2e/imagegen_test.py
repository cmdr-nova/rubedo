"""Subscription image generation through the real daemon, with offline OAuth
and image HTTP fixtures. Catch cross-session reference leaks, paid-request
replays, malformed output publication, and accidental file overwrites.
"""

import base64
import json
import time
import unittest
from pathlib import Path
from typing import Any

from _imagegen_support import ImageService, png
from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    latest_user,
    operation_id,
    python,
    text,
)


@exclusive
class ImagegenTest(unittest.TestCase):
    def setUp(self) -> None:
        self.service = ImageService()
        self.addCleanup(self.service.close)
        self.code = ""
        self.pending_cell = False

        def script(request: dict[str, Any]) -> Reply:
            if (
                self.pending_cell
                and request["messages"][-1].get("role") == "user"
                and latest_user(request).startswith("run image cell")
            ):
                self.pending_cell = False
                return python(self.code)
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_TEST_CODEX_IMAGE_ENDPOINT"] = self.service.url
            app.store_secrets(
                "accounts",
                {
                    "openai-codex": {
                        "type": "oauth",
                        "access": "image-fixture-access",
                        "refresh": "never-refresh-fixture",
                        "expires": int(time.time() * 1000) + 86400000,
                        "accountId": "image-fixture-account",
                        "email": "image@example.invalid",
                    }
                },
            )

        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        self.select_extensions({"imagegen": True})
        self.reload()

    def select_extensions(
        self, choices: dict[str, bool], session: str | None = None
    ) -> dict[str, Any]:
        route = f"/sessions/{session or self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route,
            {"selection": {"extensions": choices}},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            return json.load(response)

    def reload(self, session: str | None = None) -> None:
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            result = json.load(response)
        self.assertEqual(result["session"]["state"], "applied", result)

    def test_unknown_provider_is_refused_without_network_or_fallback(self) -> None:
        output = self.refused(
            "imagegen.generate('must not fallback', provider='missing-driver')"
        )
        self.assertIn("provider", output.lower())
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))

    def test_driver_selection_tracks_loaded_composition_after_reload(self) -> None:
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        drivers = json.loads(output)
        self.assertEqual([driver["name"] for driver in drivers], ["codex"])
        self.assertTrue(drivers[0]["label"])
        self.select_extensions({"codex": False})
        # Saving intent does not remove a loaded driver before reload.
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        self.assertEqual(json.loads(output), drivers)
        self.reload()
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        self.assertEqual(json.loads(output), [])
        output = self.refused("imagegen.generate('no active driver')")
        self.assertIn("provider", output.lower())
        self.assertEqual(self.service.requests, [])
        self.select_extensions({"codex": True})
        self.reload()
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        self.assertEqual(json.loads(output), drivers)
        self.cell("await imagegen.generate('explicit active driver', provider='codex')")
        self.assertEqual(len(self.service.requests), 1)

    def test_imagegen_can_be_disabled_and_reenabled_independently(self) -> None:
        self.select_extensions({"imagegen": False})
        self.reload()
        output, _ = self.cell("print('imagegen' in globals())")
        self.assertEqual(output, "False")
        self.select_extensions({"imagegen": True})
        self.reload()
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        self.assertEqual([driver["name"] for driver in json.loads(output)], ["codex"])
        self.assertEqual(self.service.requests, [])

    def cell(self, code: str, session: str | None = None) -> tuple[str, dict[str, Any]]:
        self.code = code
        self.pending_cell = True
        session = session or self.session
        before = sum(
            item["kind"] == "tool_result" for item in self.app.history(session)["items"]
        )
        self.app.prompt(session, "run image cell").close()
        self.app.idle(session)
        tools = [
            item
            for item in self.app.history(session)["items"]
            if item["kind"] == "tool_result"
        ]
        self.assertEqual(
            len(tools), before + 1, "script did not execute exactly one new cell"
        )
        tool = tools[-1]
        result = next(
            json.loads(part["value"])
            for part in tool["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(result["status"], "ok", result)
        return result["output"].strip(), tool

    def refused(self, expression: str, session: str | None = None) -> str:
        output, _ = self.cell(
            f"""try:
    await {expression}
except Exception as error:
    print(type(error).__name__, str(error))
else:
    raise AssertionError('image generation unexpectedly succeeded')
""",
            session,
        )
        return output

    def test_generation_saves_metadata_and_explicit_preview_attaches_image(
        self,
    ) -> None:
        output, tool = self.cell(
            "r = await imagegen.generate('draw an amber square', "
            "transparent_background=True)\nprint(json.dumps(r))\nshow_image(r.path)"
        )
        result = json.loads(output)
        self.assertEqual(Path(result["path"]).read_bytes(), self.service.image)
        self.assertEqual(
            (result["mime_type"], result["width"], result["height"], result["bytes"]),
            ("image/png", 3, 2, len(self.service.image)),
        )
        self.assertEqual(result["request_id"], "request-fixture")
        self.assertEqual(result["generation_id"], "generation-fixture")
        self.assertTrue(any(part["kind"] == "image" for part in tool["content"]), tool)
        [request] = self.service.requests
        self.assertEqual(request["path"], "/backend-api/codex/images/generations")
        self.assertEqual(
            request["headers"].get("authorization"), "Bearer image-fixture-access"
        )
        self.assertEqual(
            request["headers"].get("chatgpt-account-id"), "image-fixture-account"
        )
        self.assertEqual(request["body"]["prompt"], "draw an amber square")
        self.assertEqual(request["body"]["background"], "transparent")
        self.assertEqual(request["body"]["model"], "gpt-image-2")
        self.assertEqual(request["body"]["size"], "auto")
        self.assertEqual(request["body"]["quality"], "auto")

    def test_local_reference_is_validated_and_sent_to_edits(self) -> None:
        local = self.app.workspace / "reference.png"
        local.write_bytes(png(2, 4))
        self.cell(
            f"r = await imagegen.generate('repaint', references=[{str(local)!r}"
            "])\nprint(r.path)"
        )
        [request] = self.service.requests
        self.assertEqual(request["path"], "/backend-api/codex/images/edits")
        self.assertIn(
            base64.b64encode(local.read_bytes()).decode(), json.dumps(request["body"])
        )
        self.assertEqual(request["body"]["background"], "opaque")
        invalid = self.app.workspace / "not-image.png"
        invalid.write_bytes(b"not an image")
        self.refused(f"imagegen.generate('no', references=[{str(invalid)!r}])")
        self.refused(f"imagegen.generate('no', references={[str(local)] * 6!r})")
        self.assertEqual(len(self.service.requests), 1)

    def test_five_mixed_references_preserve_order_and_transcript_images_stay_in_session(
        self,
    ) -> None:
        images = [png(2, 3), png(4, 5)]
        self.app.api(
            f"/sessions/{self.session}/inputs/{operation_id()}",
            {
                "kind": "message",
                "text": "two references",
                "images": [
                    {"mime_type": "image/png", "data": base64.b64encode(image).decode()}
                    for image in images
                ],
            },
            method="PUT",
        ).close()
        self.app.idle(self.session)
        output, _ = self.cell(
            "page = await imagegen.references()\nprint(json.dumps(page))"
        )
        page = json.loads(output)
        self.assertEqual(len(page["images"]), 2, page)
        refs = [image["reference"] for image in page["images"]]
        self.assertEqual(
            [(image["width"], image["height"]) for image in page["images"]],
            [(2, 3), (4, 5)],
        )
        for image in page["images"]:
            self.assertEqual(
                image["reference"], f"transcript:{image['seq']}:{image['index']}"
            )
        local_images = [png(6, 7), png(8, 9), png(10, 11)]
        local_paths = [self.app.workspace / f"local-{index}.png" for index in range(3)]
        for path, image in zip(local_paths, local_images, strict=True):
            path.write_bytes(image)
        mixed = [
            str(local_paths[0]),
            refs[1],
            str(local_paths[1]),
            refs[0],
            str(local_paths[2]),
        ]
        self.cell(
            "r = await imagegen.generate('combine all five in order', references="
            f"{mixed!r})\n"
            "show_image(r.path)"
        )
        [request] = self.service.requests
        self.assertEqual(
            request["body"]["images"],
            [
                {
                    "image_url": "data:image/png;base64,"
                    + base64.b64encode(image).decode()
                }
                for image in [
                    local_images[0],
                    images[1],
                    local_images[1],
                    images[0],
                    local_images[2],
                ]
            ],
        )
        output, _ = self.cell("print(json.dumps(await imagegen.references()))")
        self.assertEqual(len(json.loads(output)["images"]), 3)
        # A second session has transcript rows at the same sequence numbers, but
        # no image. A valid-looking reference must not consult the first session.
        other = self.app.session()
        self.select_extensions({"imagegen": True}, other)
        self.reload(other)
        self.refused(f"imagegen.generate('must not leak', references={refs!r})", other)
        self.assertEqual(len(self.service.requests), 1)
        output, _ = self.cell("print(json.dumps(await imagegen.references()))", other)
        self.assertEqual(json.loads(output)["images"], [])

    def test_reference_pagination_advances_across_rows_without_images(self) -> None:
        for _ in range(3):
            self.app.prompt(self.session, "plain row").close()
            self.app.idle(self.session)
        output, _ = self.cell(
            "print(json.dumps(await imagegen.references(after=0, limit=1)))"
        )
        page = json.loads(output)
        self.assertEqual(page["images"], [])
        self.assertGreater(page["next_after"], 0)
        self.assertTrue(page["has_more"])

    def test_auth_and_rate_errors_retain_request_id_and_never_retry_or_fallback(
        self,
    ) -> None:
        for status in (401, 403, 429):
            with self.subTest(status=status):
                self.service.status = status
                self.service.body = {"error": {"message": f"fixture refusal {status}"}}
                before = len(self.service.requests)
                output = self.refused("imagegen.generate('one request only')")
                self.assertIn(str(status), output)
                self.assertIn("request-fixture", output)
                self.assertEqual(len(self.service.requests), before + 1)

    def test_malformed_response_or_invalid_image_never_publishes_output(self) -> None:
        for body in (
            b"not json",
            {"data": []},
            {"data": [{"b64_json": "%%%"}]},
            {"data": [{"b64_json": base64.b64encode(b"not png").decode()}]},
            {
                "data": [
                    {"b64_json": base64.b64encode(self.service.image[:-8]).decode()}
                ]
            },
            {
                "data": [
                    {
                        "b64_json": base64.b64encode(self.service.image).decode(),
                        "generation_id": "x" * 1025,
                    }
                ]
            },
        ):
            with self.subTest(body=body):
                self.service.body = body
                destination = self.app.workspace / "invalid-result.png"
                before = len(self.service.requests)
                self.refused(
                    f"imagegen.generate('invalid result', output={str(destination)!r})"
                )
                self.assertFalse(destination.exists())
                self.assertEqual(len(self.service.requests), before + 1)

    def test_large_valid_output_saves_and_previews_within_host_frame_limit(
        self,
    ) -> None:
        self.service.image = png(1200, 1200, noise=True)
        self.assertGreater(len(self.service.image), 4 * 1024 * 1024)
        self.assertLess(len(self.service.image), 5 * 1024 * 1024)
        self.service.body = {
            "data": [{"b64_json": base64.b64encode(self.service.image).decode()}]
        }
        output, tool = self.cell(
            "r = await imagegen.generate('large image')\nprint(json.dumps(r))\n"
            "show_image(r.path)"
        )
        result = json.loads(output)
        self.assertEqual(Path(result["path"]).read_bytes(), self.service.image)
        self.assertEqual(result["bytes"], len(self.service.image))
        self.assertTrue(any(part["kind"] == "image" for part in tool["content"]))
        self.assertEqual(len(self.service.requests), 1)

    def test_oversized_response_never_publishes_output_or_retries(self) -> None:
        self.service.body = (
            b'{"data":[{"b64_json":"' + b"A" * (29 * 1024 * 1024) + b'"}]}'
        )
        destination = self.app.workspace / "oversized.png"
        self.refused(
            f"imagegen.generate('oversized result', output={str(destination)!r})"
        )
        self.assertFalse(destination.exists())
        self.assertEqual(len(self.service.requests), 1)

    def test_cancelled_accepted_request_is_not_replayed(self) -> None:
        self.service.block = True
        self.code = "await imagegen.generate('cancel after acceptance')"
        self.pending_cell = True
        input_id = operation_id()
        self.app.api(
            f"/sessions/{self.session}/inputs/{input_id}",
            {
                "kind": "message",
                "text": "run image cell",
            },
            method="PUT",
        ).close()
        self.assertTrue(
            self.service.started.wait(15), "image request never reached fixture"
        )
        self.app.api(f"/sessions/{self.session}/inputs/{input_id}/cancel", {}).close()
        try:
            # The service cannot complete until released: idle and the next turn
            # must therefore result from cancellation, not a winning generation.
            self.app.idle(self.session, timeout=10)
            self.assertTrue(
                self.service.disconnected.wait(5),
                "cancelled image request left its upstream socket open",
            )
            self.app.prompt(self.session, "continue without generating").close()
            self.app.idle(self.session, timeout=10)
            self.assertEqual(len(self.service.requests), 1)
            self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))
        finally:
            self.service.release.set()

    def background(self, prompt: str) -> tuple[Path, str]:
        """Start a blocked generation in a cell that detaches, and return the
        file its outcome is written to and the backgrounded cell's ID."""
        self.app.restart(
            prepare=lambda app: app.env.update(ALBEDO_CELL_BACKGROUND_SECONDS="0.5")
        )
        self.service.block = True
        self.addCleanup(self.service.release.set)
        outcome = self.app.workspace / "image-outcome.json"
        self.code = f"""import pathlib
try:
    r = await imagegen.generate({prompt!r})
    outcome = {{'path': str(r.path)}}
except Exception as error:
    outcome = {{'error': str(error)}}
pathlib.Path({str(outcome)!r}).write_text(json.dumps(outcome))
"""
        self.pending_cell = True
        self.app.prompt(self.session, "run image cell").close()
        self.assertTrue(
            self.service.started.wait(15), "image request never reached fixture"
        )
        self.app.idle(self.session)
        tool = [
            item
            for item in self.app.history(self.session)["items"]
            if item["kind"] == "tool_result"
        ][-1]
        result = next(
            json.loads(part["value"])
            for part in tool["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(result["status"], "backgrounded", result)
        return outcome, result["cell_id"]

    def outcome(self, path: Path) -> dict[str, Any]:
        deadline = time.monotonic() + 30
        while not path.exists():
            if time.monotonic() > deadline:
                self.fail("background image cell never recorded an outcome")
            time.sleep(0.1)
        return json.loads(path.read_text())

    def test_running_generation_survives_a_reload_that_keeps_imagegen(self) -> None:
        outcome, _ = self.background("survive reload")
        self.reload()
        self.assert_running(outcome)
        self.service.release.set()
        result = self.outcome(outcome)
        self.assertIn("path", result, result)
        self.assertTrue(Path(result["path"]).is_file())
        self.assertEqual(len(self.service.requests), 1)

    def test_cancelling_after_a_reload_reaches_the_running_generation(self) -> None:
        outcome, cell_id = self.background("cancel after reload")
        self.reload()
        self.assert_running(outcome)
        self.cell(f"print(await cells.cancel({cell_id!r}))")
        # The fixture holds the request until released: a dropped socket can
        # only come from the new routes' cancellation reaching the call.
        self.assertTrue(
            self.service.disconnected.wait(10),
            "cancellation after reload left the upstream socket open",
        )
        self.assertEqual(len(self.service.requests), 1)
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))

    def assert_running(self, outcome: Path) -> None:
        """The generation still runs: a turn after the reload finishes while
        the fixture holds its request, and the request's socket stays open."""
        self.cell("print('after reload')")
        if outcome.exists():
            self.fail(f"reload ended the running generation: {outcome.read_text()}")
        self.assertFalse(self.service.disconnected.is_set())

    def test_disabling_imagegen_stops_a_generation_outliving_its_cell(self) -> None:
        self.service.block = True
        self.addCleanup(self.service.release.set)
        # The task outlives its cell, so no running cell holds the kernel and
        # the reload may replace it.
        self.cell(
            "image_task = asyncio.ensure_future(imagegen.generate('stop on disable'))"
        )
        self.assertTrue(
            self.service.started.wait(15), "image request never reached fixture"
        )
        self.select_extensions({"imagegen": False})
        self.reload()
        self.assertTrue(
            self.service.disconnected.wait(10),
            "disabling imagegen left the upstream socket open",
        )
        self.assertEqual(len(self.service.requests), 1)
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/generated-*")))

    def test_cancel_while_awaiting_begin_removes_admission_and_temporary_file(
        self,
    ) -> None:
        output, _ = self.cell("""from unittest.mock import patch
original_host = imagegen._host
begun = asyncio.Event()
image_calls = []
async def paused_begin(method, args):
    image_calls.append((method, args['call_id']))
    result = await original_host(method, args)
    if method == 'imagegen.begin':
        begun.set()
        await asyncio.Future()
    return result
with patch.object(imagegen, '_host', paused_begin):
    generation = asyncio.create_task(imagegen.generate('cancel while begin returns'))
    await asyncio.wait_for(begun.wait(), timeout=5)
    generation.cancel()
    try:
        await generation
    except asyncio.CancelledError:
        pass
    else:
        raise AssertionError('generation was not cancelled')
assert [method for method, _ in image_calls] == [
    'imagegen.begin',
    'imagegen.cancel',
], image_calls
assert image_calls[0][1] == image_calls[1][1]
print(json.dumps(image_calls[0][1]))
""")
        call_id = json.loads(output.splitlines()[-1])
        self.refused(
            f"imagegen._host('imagegen.generate', {{'call_id': {call_id!r}, "
            "'prompt': 'must not resume', 'references': [], "
            f"'transparent_background': False}})"
        )
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))
        self.cell("r = await imagegen.generate('fresh call after begin cancellation')")
        self.assertEqual(len(self.service.requests), 1)

    def test_cancel_before_generate_and_missing_begin_never_start_upstream(
        self,
    ) -> None:
        self.cell(
            "await imagegen._host("
            "'imagegen.begin', {'call_id': 'cancel-before-start'})\n"
            "await imagegen._host("
            "'imagegen.cancel', {'call_id': 'cancel-before-start'})\n"
        )
        for call_id in ("cancel-before-start", "never-begun"):
            self.refused(
                f"imagegen._host('imagegen.generate', {{'call_id': {call_id!r}, "
                "'prompt': 'must not start', 'references': [], "
                f"'transparent_background': False}})"
            )
            self.assertEqual(self.service.requests, [])
        self.cell(
            "r = await imagegen.generate('fresh call still works')\nprint(r.path)"
        )
        self.assertEqual(len(self.service.requests), 1)

    def test_missing_sign_in_fails_without_an_upstream_request(self) -> None:
        def remove_image_sign_in(app: Albedo) -> None:
            # Keep the reasoning provider's migrated account: otherwise input
            # admission blocks the model before it can exercise imagegen auth.
            accounts = json.loads((app.home / "creds.json").read_text())["accounts"]
            self.assertIn("openai", accounts)
            self.assertIn("openai-codex", accounts)
            del accounts["openai-codex"]
            app.store_secrets("accounts", accounts)

        self.app.restart(prepare=remove_image_sign_in)
        output = self.refused("imagegen.generate('must sign in')")
        self.assertTrue("sign" in output.lower() or "/login" in output, output)
        self.assertEqual(self.service.requests, [])

    def test_connection_loss_after_acceptance_is_not_replayed(self) -> None:
        self.service.drop = True
        self.refused("imagegen.generate('accepted but outcome unknown')")
        self.assertEqual(len(self.service.requests), 1)
        # A later ordinary model turn must not resume or retry the paid request.
        self.app.prompt(self.session, "continue without generating").close()
        self.app.idle(self.session)
        self.assertEqual(len(self.service.requests), 1)
