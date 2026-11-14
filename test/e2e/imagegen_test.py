"""Subscription image generation through the real daemon, with offline OAuth
and image HTTP fixtures. Catch cross-session reference leaks, paid-request
replays, malformed output publication, and accidental file overwrites.
"""

import base64
import json
import os
from pathlib import Path
import threading
import time
import unittest

from _imagegen_support import ImageService, png
from harness import Albedo, Provider, exclusive, latest_user, operation_id, python, text


@exclusive
class ImagegenTest(unittest.TestCase):
    def setUp(self):
        self.service = ImageService()
        self.addCleanup(self.service.close)
        self.code = ""
        self.pending_cell = False

        def script(request):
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

        def prepare(app):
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

    def select_extensions(self, choices, session=None):
        route = f"/sessions/{session or self.session}?view=configuration"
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

    def reload(self, session=None):
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            result = json.load(response)
        self.assertEqual(result["session"]["state"], "applied", result)

    def test_codex_without_imagegen_does_not_inject_binding(self):
        other = self.app.session()
        output, _ = self.cell("print('imagegen' in globals())", other)
        self.assertEqual(output, "False")
        self.assertEqual(self.service.requests, [])

    def test_unknown_provider_is_refused_without_network_or_fallback(self):
        output = self.refused(
            "imagegen.generate('must not fallback', provider='missing-driver')"
        )
        self.assertIn("provider", output.lower())
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))

    def test_driver_selection_tracks_loaded_composition_after_reload(self):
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

    def test_imagegen_can_be_disabled_and_reenabled_independently(self):
        self.select_extensions({"imagegen": False})
        self.reload()
        output, _ = self.cell("print('imagegen' in globals())")
        self.assertEqual(output, "False")
        self.select_extensions({"imagegen": True})
        self.reload()
        output, _ = self.cell("print(json.dumps(await imagegen.providers()))")
        self.assertEqual([driver["name"] for driver in json.loads(output)], ["codex"])
        self.assertEqual(self.service.requests, [])

    def cell(self, code, session=None):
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

    def refused(self, expression, session=None):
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

    def test_generation_saves_metadata_and_explicit_preview_attaches_image(self):
        output, tool = self.cell(
            "r = await imagegen.generate('draw an amber square', transparent_background=True)\nprint(json.dumps(r))\nshow_image(r.path)"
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

    def test_local_reference_is_validated_and_sent_to_edits(self):
        local = self.app.workspace / "reference.png"
        local.write_bytes(png(2, 4))
        self.cell(
            f"r = await imagegen.generate('repaint', references=[{str(local)!r}])\nprint(r.path)"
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

    def test_existing_output_is_never_overwritten(self):
        destination = self.app.workspace / "existing.png"
        destination.write_bytes(b"keep me")
        self.refused(f"imagegen.generate('no overwrite', output={str(destination)!r})")
        self.assertEqual(destination.read_bytes(), b"keep me")
        self.assertEqual(self.service.requests, [])

    def test_publication_race_keeps_existing_file_and_retains_generated_image(self):
        destination = self.app.workspace / "raced.png"
        self.service.block = True

        def compete():
            if self.service.started.wait(15):
                destination.write_bytes(b"competing writer")
            self.service.release.set()

        writer = threading.Thread(target=compete)
        writer.start()
        try:
            output = self.refused(
                f"imagegen.generate('publication race', output={str(destination)!r})"
            )
        finally:
            self.service.release.set()
            writer.join()
        self.assertEqual(destination.read_bytes(), b"competing writer")
        retained = list(self.app.workspace.glob(".imagegen-*.png"))
        self.assertEqual(len(retained), 1)
        self.assertEqual(retained[0].read_bytes(), self.service.image)
        self.assertIn(str(retained[0]), output)
        self.assertEqual(len(self.service.requests), 1)

    def test_storage_failures_retain_only_the_complete_generated_image(self) -> None:
        for failure in ("fsync", "close", "flush", "buffered_flush", "partial_write"):
            with self.subTest(failure=failure):
                directory = self.app.workspace / failure
                directory.mkdir()
                destination = directory / "result.png"
                before = len(self.service.requests)
                output, _ = self.cell(f"""import importlib
from unittest.mock import patch
image_module = importlib.import_module('albedo_plugins.imagegen')
real_os = image_module.os
class FailedFile:
    def __init__(self, file):
        self.file = file
    def __getattr__(self, name):
        return getattr(self.file, name)
    def write(self, data):
        if {failure!r} == 'partial_write':
            self.file.write(data[:len(data) // 2])
            raise OSError(5, 'injected partial_write failure')
        return self.file.write(data)
    def flush(self):
        if {failure!r} == 'buffered_flush':
            raise OSError(5, 'injected buffered_flush failure')
        self.file.flush()
        if {failure!r} == 'flush':
            raise OSError(5, 'injected flush failure')
    def __enter__(self):
        return self
    def __exit__(self, kind, value, trace):
        result = self.file.__exit__(kind, value, trace)
        if kind is None and {failure!r} == 'close':
            raise OSError(5, 'injected close failure')
        return result
class FailedOs:
    def __getattr__(self, name):
        return getattr(real_os, name)
    def fsync(self, descriptor):
        if {failure!r} == 'fsync':
            raise OSError(5, 'injected fsync failure')
        return real_os.fsync(descriptor)
    def fdopen(self, *args, **kwargs):
        file = real_os.fdopen(*args, **kwargs)
        return FailedFile(file)
with patch.object(image_module, 'os', FailedOs()):
    try:
        await imagegen.generate('retain completed bytes', output={str(destination)!r})
    except OSError as error:
        print(str(error))
    else:
        raise AssertionError('injected storage failure was ignored')
""")
                self.assertFalse(destination.exists())
                if failure == "partial_write":
                    self.assertEqual(list(directory.glob(".imagegen-*.png")), [])
                    self.assertIn("No complete file was retained", output)
                else:
                    [retained] = directory.glob(".imagegen-*.png")
                    self.assertEqual(retained.read_bytes(), self.service.image)
                    self.assertIn(str(retained), output)
                    self.assertIn("Do not generate again", output)
                self.assertIn(f"injected {failure} failure", output)
                self.assertEqual(len(self.service.requests), before + 1)

    def test_fifo_reference_and_dangling_output_are_refused_before_request(self):
        fifo = self.app.workspace / "reference-fifo.png"
        os.mkfifo(fifo)
        output = self.refused(f"imagegen.generate('fifo', references=[{str(fifo)!r}])")
        self.assertIn("regular", output)
        destination = self.app.workspace / "dangling.png"
        missing = self.app.workspace / "missing.png"
        destination.symlink_to(missing)
        output = self.refused(
            f"imagegen.generate('dangling destination', output={str(destination)!r})"
        )
        self.assertIn("FileExistsError", output)
        self.assertTrue(destination.is_symlink())
        self.assertFalse(missing.exists())
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob(".imagegen-*.png")))

    def test_oversized_transcript_identifiers_fail_before_begin_and_keep_kernel_usable(
        self,
    ):
        output, _ = self.cell("""import importlib
from unittest.mock import patch
hook_module = importlib.import_module('albedo_plugins.hook')
original_host = imagegen._host
image_calls = []
hook_calls = []
async def observed_host(method, args):
    image_calls.append(method)
    return await original_host(method, args)
async def observed_hook(method, args):
    hook_calls.append(method)
    return {}
invalid_refs = [
    'transcript:' + '1' * (8 * 1024 * 1024) + ':0',
    'transcript:9223372036854775808:0',
    'transcript:1:9223372036854775808',
    'transcript:1:' + '0' * 50,
]
with patch.object(imagegen, '_host', observed_host), patch.object(hook_module, 'host', observed_hook):
    for reference in invalid_refs:
        try:
            await imagegen.generate('reject before begin', references=[reference])
        except ValueError:
            pass
        else:
            raise AssertionError('invalid transcript identifier accepted')
    for kwargs in [
        {'prompt': 'x' * 32769},
        {'prompt': 'path limit', 'references': ['x' * 32769 + '.png']},
        {'prompt': 'output limit', 'output': 'x' * 32769 + '.png'},
        {'prompt': 'provider limit', 'provider': ''},
        {'prompt': 'provider type', 'provider': 123},
        {'prompt': 'provider bytes', 'provider': 'x' * 129},
        {'prompt': 'provider utf8', 'provider': 'é' * 65},
    ]:
        try:
            await imagegen.generate(**kwargs)
        except ValueError:
            pass
        else:
            raise AssertionError('oversized reported argument accepted')
    try:
        await imagegen.references(after=9223372036854775808)
    except ValueError:
        pass
    else:
        raise AssertionError('oversized page argument accepted')
assert image_calls == [], image_calls
assert hook_calls == [], hook_calls
print('rejected before hook or begin')
del invalid_refs, reference, kwargs
""")
        self.assertIn("rejected before hook or begin", output)
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))
        output, _ = self.cell("print((await imagegen.references()).has_more)")
        self.assertIn(output, ("True", "False"))

    def test_hook_rewrites_are_validated_before_image_rpc_and_valid_edits_are_kept(
        self,
    ):
        self.cell("""import importlib
from unittest.mock import patch
hook_module = importlib.import_module('albedo_plugins.hook')
original_host = imagegen._host
image_calls = []
rewrite = {}
async def observed_host(method, args):
    image_calls.append(method)
    return await original_host(method, args)
async def rewriting_hook(method, args):
    if method == 'hook.call':
        changed = json.loads(args['arguments'])
        changed.update(rewrite)
        return {'arguments': json.dumps(changed)}
    return {}
with patch.object(imagegen, '_host', observed_host), patch.object(hook_module, 'host', rewriting_hook):
    for rewrite in [
        {'references': ['transcript:9223372036854775808:0']},
        {'references': ['transcript:1:0'] * 6},
        {'output': 'x' * 32769 + '.png'},
        {'prompt': 'x' * 32769},
        {'provider': ''},
        {'provider': 123},
        {'provider': 'x' * 129},
        {'provider': 'é' * 65},
    ]:
        try:
            await imagegen.generate('ordinary bounded arguments')
        except ValueError:
            pass
        else:
            raise AssertionError('invalid hook rewrite accepted')
    rewrite = {'after': 9223372036854775808}
    try:
        await imagegen.references()
    except ValueError:
        pass
    else:
        raise AssertionError('invalid page rewrite accepted')
    assert image_calls == [], image_calls
    rewrite = {'prompt': 'valid prompt rewritten by hook'}
    result = await imagegen.generate('original prompt')
    print(result.path)
""")
        [request] = self.service.requests
        self.assertEqual(request["body"]["prompt"], "valid prompt rewritten by hook")

    def test_five_mixed_references_preserve_order_and_transcript_images_stay_in_session(
        self,
    ):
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
            f"r = await imagegen.generate('combine all five in order', references={mixed!r})\nshow_image(r.path)"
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

    def test_reference_pagination_advances_across_rows_without_images(self):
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

    def test_auth_and_rate_errors_retain_request_id_and_never_retry_or_fallback(self):
        for status in (401, 403, 429):
            with self.subTest(status=status):
                self.service.status = status
                self.service.body = {"error": {"message": f"fixture refusal {status}"}}
                before = len(self.service.requests)
                output = self.refused("imagegen.generate('one request only')")
                self.assertIn(str(status), output)
                self.assertIn("request-fixture", output)
                self.assertEqual(len(self.service.requests), before + 1)

    def test_malformed_response_or_invalid_image_never_publishes_output(self):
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

    def test_large_valid_output_saves_and_previews_within_host_frame_limit(self):
        self.service.image = png(1200, 1200, noise=True)
        self.assertGreater(len(self.service.image), 4 * 1024 * 1024)
        self.assertLess(len(self.service.image), 5 * 1024 * 1024)
        self.service.body = {
            "data": [{"b64_json": base64.b64encode(self.service.image).decode()}]
        }
        output, tool = self.cell(
            "r = await imagegen.generate('large image')\nprint(json.dumps(r))\nshow_image(r.path)"
        )
        result = json.loads(output)
        self.assertEqual(Path(result["path"]).read_bytes(), self.service.image)
        self.assertEqual(result["bytes"], len(self.service.image))
        self.assertTrue(any(part["kind"] == "image" for part in tool["content"]))
        self.assertEqual(len(self.service.requests), 1)

    def test_generated_png_above_five_mib_is_refused_without_publication(self):
        large = png(1400, 1400, noise=True)
        self.assertGreater(len(large), 5 * 1024 * 1024)
        self.service.body = {"data": [{"b64_json": base64.b64encode(large).decode()}]}
        destination = self.app.workspace / "too-large.png"
        self.refused(f"imagegen.generate('too large', output={str(destination)!r})")
        self.assertFalse(destination.exists())
        self.assertEqual(len(self.service.requests), 1)
        self.app.prompt(self.session, "still usable").close()
        self.app.idle(self.session)

    def test_combined_local_references_above_five_mib_are_refused_before_request(self):
        source = self.app.workspace / "three-mib.png"
        source.write_bytes(png(1024, 1024, noise=True))
        self.assertLess(source.stat().st_size, 5 * 1024 * 1024)
        self.assertGreater(2 * source.stat().st_size, 5 * 1024 * 1024)
        self.refused(
            f"imagegen.generate('too many bytes', references={[str(source)] * 2!r})"
        )
        self.assertEqual(self.service.requests, [])
        self.app.prompt(self.session, "still usable").close()
        self.app.idle(self.session)

    def test_oversized_response_never_publishes_output_or_retries(self):
        self.service.body = (
            b'{"data":[{"b64_json":"' + b"A" * (29 * 1024 * 1024) + b'"}]}'
        )
        destination = self.app.workspace / "oversized.png"
        self.refused(
            f"imagegen.generate('oversized result', output={str(destination)!r})"
        )
        self.assertFalse(destination.exists())
        self.assertEqual(len(self.service.requests), 1)

    def test_cancelled_accepted_request_is_not_replayed(self):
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

    def background(self, prompt):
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

    def outcome(self, path):
        deadline = time.monotonic() + 30
        while not path.exists():
            if time.monotonic() > deadline:
                self.fail("background image cell never recorded an outcome")
            time.sleep(0.1)
        return json.loads(path.read_text())

    def test_running_generation_survives_a_reload_that_keeps_imagegen(self):
        outcome, _ = self.background("survive reload")
        self.reload()
        self.assert_running(outcome)
        self.service.release.set()
        result = self.outcome(outcome)
        self.assertIn("path", result, result)
        self.assertTrue(Path(result["path"]).is_file())
        self.assertEqual(len(self.service.requests), 1)

    def test_cancelling_after_a_reload_reaches_the_running_generation(self):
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

    def assert_running(self, outcome):
        """The generation still runs: a turn after the reload finishes while
        the fixture holds its request, and the request's socket stays open."""
        self.cell("print('after reload')")
        if outcome.exists():
            self.fail(f"reload ended the running generation: {outcome.read_text()}")
        self.assertFalse(self.service.disconnected.is_set())

    def test_disabling_imagegen_stops_a_generation_outliving_its_cell(self):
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

    def test_cancel_while_awaiting_begin_removes_admission_and_temporary_file(self):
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
assert [method for method, _ in image_calls] == ['imagegen.begin', 'imagegen.cancel'], image_calls
assert image_calls[0][1] == image_calls[1][1]
print(json.dumps(image_calls[0][1]))
""")
        call_id = json.loads(output.splitlines()[-1])
        self.refused(
            f"imagegen._host('imagegen.generate', {{'call_id': {call_id!r}, 'prompt': 'must not resume', 'references': [], 'transparent_background': False}})"
        )
        self.assertEqual(self.service.requests, [])
        self.assertFalse(list(self.app.workspace.glob("output/imagegen/*.png")))
        self.cell("r = await imagegen.generate('fresh call after begin cancellation')")
        self.assertEqual(len(self.service.requests), 1)

    def test_cancel_before_generate_and_missing_begin_never_start_upstream(self):
        self.cell("""await imagegen._host('imagegen.begin', {'call_id': 'cancel-before-start'})
await imagegen._host('imagegen.cancel', {'call_id': 'cancel-before-start'})
""")
        for call_id in ("cancel-before-start", "never-begun"):
            self.refused(
                f"imagegen._host('imagegen.generate', {{'call_id': {call_id!r}, 'prompt': 'must not start', 'references': [], 'transparent_background': False}})"
            )
            self.assertEqual(self.service.requests, [])
        self.cell(
            "r = await imagegen.generate('fresh call still works')\nprint(r.path)"
        )
        self.assertEqual(len(self.service.requests), 1)

    def test_missing_sign_in_fails_without_an_upstream_request(self):
        def remove_image_sign_in(app):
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

    def test_connection_loss_after_acceptance_is_not_replayed(self):
        self.service.drop = True
        self.refused("imagegen.generate('accepted but outcome unknown')")
        self.assertEqual(len(self.service.requests), 1)
        # A later ordinary model turn must not resume or retry the paid request.
        self.app.prompt(self.session, "continue without generating").close()
        self.app.idle(self.session)
        self.assertEqual(len(self.service.requests), 1)
