"""Kernel and stop-helper names remain visible without changing launch behavior."""

import ast
import subprocess
import unittest
from collections.abc import Callable
from typing import Any

from harness import Albedo, Provider, Reply, exclusive, python, text
from kernel_support import ModelCells, process_name


@exclusive
class ProcessNameTests(ModelCells, unittest.TestCase):
    def boot(self, prepare: Callable[[Albedo], Any]) -> None:
        self.cells = []

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def kernel_pid(self) -> int:
        result, _ = self.cell("hold = run('sleep', '120')\nos.getpid()")
        self.assertEqual(result["status"], "ok", result)
        return ast.literal_eval(result["value"])

    def test_kernel_and_signal_helper_have_role_names(self) -> None:
        def prepare(app: Albedo) -> None:
            directory = app.home / "bin"
            directory.mkdir()
            for role in ("kernel", "signal"):
                (directory / ("albedo-" + role)).symlink_to("/missing-python")

        self.boot(prepare)
        pid = self.kernel_pid()
        self.assertEqual(process_name(pid), "albedo-kernel")
        print("kernel comm:", process_name(pid))
        resource = f"/sessions/{self.session}/configuration"
        with self.app.api(resource) as response:
            validator = response.getheader("ETag")
            response.read()
        self.app.api(
            resource.removesuffix("/configuration"),
            method="DELETE",
            headers={"If-Match": validator},
        ).close()
        listing = subprocess.check_output(
            ["ps", "-axo", "pid=,ppid=,command="], text=True
        )
        parents: dict[int, int] = {}
        helpers = []
        for line in listing.splitlines():
            pid_text, parent_text, command = line.split(None, 2)
            child = int(pid_text)
            parents[child] = int(parent_text)
            if "albedo_signal.py --serve" in command:
                helpers.append(child)
        daemon = self.app.connection["pid"]

        def belongs_to_daemon(child: int) -> bool:
            while child > 1 and child in parents and child != daemon:
                child = parents[child]
            return child == daemon

        helpers = [pid for pid in helpers if belongs_to_daemon(pid)]
        self.assertEqual(len(helpers), 1, listing)
        self.assertEqual(process_name(helpers[0]), "albedo-signal")
        print("signal comm:", process_name(helpers[0]))

    def test_unwritable_alias_directory_keeps_kernel_launch_working(self) -> None:
        def prepare(app: Albedo) -> None:
            (app.home / "bin").write_text("not a directory")

        self.boot(prepare)
        self.assertGreater(self.kernel_pid(), 1)
