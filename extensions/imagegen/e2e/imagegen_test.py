"""Subscription image generation through the assembled daemon.

The defect class: the kernel's imagegen binding, the imagegen admission, the
codex driver and the stored ChatGPT sign-in fail to join, so a generation
sends the wrong request upstream, publishes or previews something other than
the image it got back, loses the request id of a refusal, or sends a paid
request twice. The request starts in a real kernel and its image comes back
across the kernel link, so only the assembled system shows the whole path.
The admission's lifecycle (cancellation, reloads, leases) is tested in
extensions/imagegen/test, argument checks and publication in
test/harness/imagegen_plugin_test.py, and driver choice in
apps/albedo/test/albedo/composition/imagegen_plugin_test.gleam.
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

    def test_a_generation_reaches_codex_once_and_publishes_its_image(self) -> None:
        # Large enough that its preview nears the kernel link's frame limit.
        self.service.image = png(1200, 1200, noise=True)
        self.assertGreater(len(self.service.image), 4 * 1024 * 1024)
        self.service.body = {
            "data": [
                {
                    "b64_json": base64.b64encode(self.service.image).decode(),
                    "generation_id": "generation-fixture",
                }
            ]
        }
        local = self.app.workspace / "reference.png"
        local.write_bytes(png(2, 4))
        output, tool = self.cell(
            "r = await imagegen.generate('repaint it amber', "
            f"references=[{str(local)!r}], transparent_background=True)\n"
            "print(json.dumps(r))\nshow_image(r.path)"
        )
        result = json.loads(output)
        self.assertEqual(Path(result["path"]).read_bytes(), self.service.image)
        self.assertEqual(
            (result["mime_type"], result["width"], result["height"], result["bytes"]),
            ("image/png", 1200, 1200, len(self.service.image)),
        )
        self.assertEqual(result["request_id"], "request-fixture")
        self.assertEqual(result["generation_id"], "generation-fixture")
        self.assertTrue(any(part["kind"] == "image" for part in tool["content"]), tool)
        [request] = self.service.requests
        self.assertEqual(request["path"], "/backend-api/codex/images/edits")
        self.assertEqual(
            request["headers"].get("authorization"), "Bearer image-fixture-access"
        )
        self.assertEqual(
            request["headers"].get("chatgpt-account-id"), "image-fixture-account"
        )
        self.assertEqual(request["body"]["prompt"], "repaint it amber")
        self.assertEqual(request["body"]["background"], "transparent")
        self.assertEqual(
            request["body"]["images"],
            [
                {
                    "image_url": "data:image/png;base64,"
                    + base64.b64encode(local.read_bytes()).decode()
                }
            ],
        )

        # A refusal keeps its status and request id, and is not retried.
        self.service.status = 401
        self.service.body = {"error": {"message": "fixture refusal"}}
        output = self.refused("imagegen.generate('one request only')")
        self.assertIn("401", output)
        self.assertIn("request-fixture", output)
        self.assertEqual(len(self.service.requests), 2)

        # A request whose outcome is unknown is never sent again, by the
        # binding or by a later turn.
        self.service.drop = True
        self.refused("imagegen.generate('accepted but outcome unknown')")
        self.assertEqual(len(self.service.requests), 3)
        self.app.prompt(self.session, "continue without generating").close()
        self.app.idle(self.session)
        self.assertEqual(len(self.service.requests), 3)
