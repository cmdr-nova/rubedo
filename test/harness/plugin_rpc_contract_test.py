"""Kernel plugin RPC values and failures at the Python binding boundary."""

import asyncio
import os
import select
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Never, cast
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_helper_lifetime
import albedo_spare
import hypothesis_profiles
from albedo_api import HostError, PythonApi, Record
from albedo_plugins import artifacts, cua, files, mail, paperclips, remote, webhooks


def api(host: Any) -> PythonApi:
    return cast("PythonApi", SimpleNamespace(host=host))


class PluginRpcContracts(unittest.TestCase):
    @given(message=st.text())
    @settings(max_examples=hypothesis_profiles.cases(30))
    def test_host_failures_keep_their_code_and_plugin_type(self, message: str) -> None:
        async def host(method: str, args: dict[str, Any]) -> Never:
            raise HostError("unavailable", message)

        with (
            patch.object(webhooks, "host", None, create=True),
            patch.object(mail, "host", None, create=True),
        ):
            hooks = cast("webhooks.Webhooks", webhooks.setup(api(host))["webhooks"])
            mail.setup(api(host))
            with self.assertRaises(webhooks.WebhookError) as caught:
                asyncio.run(hooks.list())
        self.assertNotIsInstance(caught.exception, mail.MailError)
        self.assertEqual(caught.exception.code, "unavailable")
        self.assertEqual(str(caught.exception), message)

    @given(hook_id=st.integers(min_value=1), vent_id=st.integers(min_value=1))
    @settings(max_examples=hypothesis_profiles.cases(20))
    def test_webhook_keys_and_paperclip_namespace(
        self, hook_id: int, vent_id: int
    ) -> None:
        data = {
            "intake_url": f"http://localhost/hooks/{hook_id}",
            "signature_header": "X-Sig",
            "signature_prefix": "sha256=",
        }
        vent = {"id": vent_id}
        host = AsyncMock(side_effect=[[data], vent, [vent], vent])
        with (
            patch.object(webhooks, "host", None, create=True),
            patch.object(paperclips, "host", None, create=True),
        ):
            hooks = cast("webhooks.Webhooks", webhooks.setup(api(host))["webhooks"])
            exports = paperclips.setup(api(host))
            clips = cast("paperclips.Paperclips", exports["paperclips"])
            hook = asyncio.run(hooks.list())[0]
            self.assertEqual(dict(hook), data)
            self.assertIsInstance(asyncio.run(clips.vent("bug", "details")), Record)
            self.assertIsInstance(asyncio.run(clips.list())[0], Record)
            self.assertEqual(asyncio.run(clips.resolve(vent_id, "fixed")).id, vent_id)
        self.assertEqual(
            [call.args[0] for call in host.await_args_list],
            [
                "webhooks.list",
                "paperclips.vent",
                "paperclips.list",
                "paperclips.resolve",
            ],
        )

    def test_artifact_url_uses_daemon_origin(self) -> None:
        host = AsyncMock(side_effect=[{"path": "/frame"}, "http://localhost:8765/"])
        with patch.object(artifacts, "host", None, create=True):
            binding = cast(
                "artifacts.Artifacts", artifacts.setup(api(host))["artifacts"]
            )
            self.assertEqual(
                asyncio.run(binding.url("id")), "http://localhost:8765/frame"
            )
        self.assertEqual(host.await_args_list[-1].args, ("artifacts.web_origin", {}))

    def test_find_reports_status_two_even_with_clipped_output(self) -> None:
        with (
            patch.object(files.shutil, "which", return_value="/bin/rg"),
            patch.object(
                files, "_run", AsyncMock(return_value=(2, "partial output", True))
            ),
            self.assertRaisesRegex(files.FilesError, "exit status 2"),
        ):

            async def find() -> Any:
                return await files.Files().find("needle")

            asyncio.run(find())

    def test_cua_and_remote_use_only_host_settings(self) -> None:
        for plugin, value in (
            (cua, {"socket": "/tmp/driver.sock"}),
            (remote, {"host": "remote.example"}),
        ):
            with self.subTest(plugin=plugin.__name__):

                def host(
                    method: str,
                    args: dict[str, Any],
                    plugin: Any = plugin,
                    value: dict[str, str] = value,
                ) -> dict[str, str]:
                    self.assertEqual(
                        method, f"{plugin.__name__.split('.')[-1]}.settings"
                    )
                    self.assertEqual(args, {})
                    return value

                with (
                    patch.object(plugin, "_settings_call", host),
                    patch(
                        "builtins.open",
                        side_effect=AssertionError("kernel opened a settings file"),
                    ),
                ):
                    self.assertEqual(plugin._settings(), value)

    def test_edit_refuses_an_oversized_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "large"
            with path.open("wb") as stream:
                stream.truncate(files._MAX_EDIT_BYTES + 1)
            with (
                patch.object(
                    Path, "open", side_effect=AssertionError("opened oversized file")
                ),
                self.assertRaisesRegex(ValueError, "file exceeds"),
            ):
                files.Files().edit(path, "old", "new")
            self.assertEqual(path.stat().st_size, files._MAX_EDIT_BYTES + 1)

    def test_spare_imports_the_relocated_hook_module(self) -> None:
        modules = albedo_spare.preload(['["hook"]'])
        self.assertEqual(modules, ["albedo_hook"])
        self.assertTrue(albedo_spare.preimport(modules))

    def test_driver_control_eof_reaps_the_process_group(self) -> None:
        reading, writing = os.pipe()
        with subprocess.Popen(
            [
                sys.executable,
                albedo_helper_lifetime.__file__,
                str(reading),
                sys.executable,
                "-c",
                "import os, time; print(os.getpid(), flush=True); time.sleep(60)",
            ],
            pass_fds=(reading,),
            stdout=subprocess.PIPE,
            text=True,
        ) as guard:
            os.close(reading)
            try:
                assert guard.stdout is not None
                self.assertTrue(select.select([guard.stdout], [], [], 10)[0])
                pid = int(guard.stdout.readline())
            finally:
                os.close(writing)
            guard.wait(timeout=10)
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
