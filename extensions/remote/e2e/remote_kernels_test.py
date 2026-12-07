"""A session whose kernel lives on another host, reached over ssh.

The daemon's PATH holds a loopback ssh that runs each command locally under
its own "remote" HOME, so the remote folder, the staged bundle and the run
directories are all distinct from the daemon's. This is the one scenario
through the real ssh process boundary: the bundle is staged on the host, the
bridge starts a kernel there, and a cell runs in the remote folder.

What the remote side does once started is checked without a daemon in
test/harness/remote_kernel_test.py, remote_plugin_test.py, ssh_archive_test.py
and ssh_login_shell_test.py; the remote extension's own rules in
extensions/remote/test.
"""

import ast
import json
import os
import shlex
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    exclusive_class,
    operation_id,
    python,
    text,
)

FAKE_SSH = """#!/bin/sh
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
# ssh -G only reads the config
[ -n "$query" ] && exit 0
exec env -i HOME={home} PATH={path} SHELL={bin}/loginsh /bin/sh -c "$*"
"""

# A login shell whose "profile" greets on stdout and stderr, as many do, and
# sources nothing else: /etc/profile would put the system python ahead of the
# fake host's. A greeting must never reach a framed stream, nor the daemon's
# log.
LOGIN_SHELL = """#!/bin/sh
if [ "$1" = -l ]; then
  shift
  echo "welcome to the fake host"
  echo "you have no mail" >&2
fi
exec /bin/sh "$@"
"""


def write(path: Path, content: str) -> None:
    path.write_text(content)
    path.chmod(0o755)


# exclusive: sets daemon PATH for loopback SSH
@exclusive_class
class RemoteKernelTests(unittest.TestCase):
    remote_home: Path

    def setUp(self) -> None:
        self.cells: list[str] = []

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        def prepare(app: Albedo) -> None:
            self.remote_home = app.root / "remote-home"
            self.remote_home.mkdir(exist_ok=True)
            root = Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            local, remote = root / "local-bin", root / "remote-bin"
            local.mkdir()
            remote.mkdir()
            write(
                local / "ssh",
                FAKE_SSH.format(
                    home=shlex.quote(str(self.remote_home)),
                    bin=shlex.quote(str(remote)),
                    path=shlex.quote(f"{remote}{os.pathsep}{app.daemon.env['PATH']}"),
                ),
            )
            write(remote / "loginsh", LOGIN_SHELL)
            os.symlink(shutil.which("python3") or sys.executable, remote / "python3")
            # Astral's release download goes to an offline fixture.
            app.daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
            app.daemon.env["PATH"] = f"{local}{os.pathsep}{app.daemon.env['PATH']}"

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.project = Path(tempfile.mkdtemp(prefix="proj-", dir=self.remote_home))

    def create(self, workspace: str) -> dict[str, Any]:
        session = operation_id()
        with self.app.api(
            f"/sessions/{session}",
            {
                "kind": "new",
                "workspace": workspace,
                "provider_profile": self.app.profile,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            return json.load(response)

    def cell(self, session: str, code: str) -> dict[str, Any]:
        """Run one cell through a model turn and return its tool result."""
        self.cells.append(code)
        self.app.prompt(session, "run it").close()
        self.app.idle(session, timeout=60)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        return results[-1]

    def test_a_remote_kernel_runs_in_the_remote_folder_from_the_staged_bundle(
        self,
    ) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        result = self.cell(
            session,
            (
                "import os, sys, albedo_bundle, pydantic\n"
                "from pathlib import Path\n"
                "(os.getcwd(), os.environ['HOME'], str(albedo_bundle.ROOT),"
                " pydantic.VERSION[:2],"
                " Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()))"
            ),
        )
        self.assertEqual(result["status"], "ok", result)
        cwd, home, bundle, *bundled = ast.literal_eval(result["value"])
        # the prepared environment carries the bundled Pydantic 2 itself
        self.assertEqual(bundled, ["2.", True])
        self.assertEqual(os.path.realpath(cwd), os.path.realpath(self.project))
        self.assertEqual(home, str(self.remote_home))
        self.assertTrue(
            bundle.startswith(
                (
                    f"{os.path.realpath(self.remote_home)}/.albedo-remote/",
                    f"{self.remote_home}/.albedo-remote/",
                )
            ),
            bundle,
        )
        # The model is told where it runs.
        system = json.dumps(self.provider.requests[0]["request"])
        self.assertIn("execute on fakehost (", system)
        log = (self.app.home / "daemon.log").read_text(errors="replace")
        self.assertNotIn("welcome to the fake host", log)
        self.assertNotIn("you have no mail", log)


if __name__ == "__main__":
    unittest.main()
