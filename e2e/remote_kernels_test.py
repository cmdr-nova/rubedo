"""Sessions whose kernel lives on another host, reached over ssh.

The daemon's PATH holds a loopback ssh that runs each command locally under
its own "remote" HOME, so remote paths, the staged bundle and the run
directories are all distinct from the daemon's. Hosts named `oldhost`,
`locked` and `gone` stand for an unsupported platform with old Python, a host that needs
a person to sign in, and one that cannot be reached.
"""

import ast
import base64
import contextlib
import hashlib
import json
import os
import pickle
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    alive,
    exclusive,
    exclusive_class,
    operation_id,
    python,
    system_prompt,
    text,
    wait_until,
)
from image_limits_test import png
from kernel_support import MARKER, editable_daemon
from memory_support import memory_dir

FAKE_SSH = """#!/bin/sh
printf '%s\\n' "$*" >> {log}
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
target=$1
shift
if [ -n "$query" ]; then
  # ssh -G only reads the config: muxed's names a ControlPath, no other does
  if [ "$target" = muxed ]; then
    echo "controlmaster auto"
    echo "controlpath {mux}"
    echo "controlpersist 1800"
  fi
  exit 0
fi
if [ "$target" = held ]; then
  printf held > {probe_started}
  while [ ! -e {release} ]; do sleep 0.05; done
fi
if [ "$target" = fakehost ] && [ -e {down} ]; then
  echo "ssh: connect to host fakehost port 22: Operation timed out" >&2
  exit 255
fi
case "$target" in
  gone) echo "ssh: connect to host gone port 22: Connection refused" >&2; exit 255 ;;
  locked) echo "locked: Permission denied (publickey)." >&2; exit 255 ;;
  quick-*)
    if [ ! -e {barrier} ]; then
      echo "ssh: connect to host $target port 22: Connection refused" >&2
      exit 255
    fi
    printf 'start %s\n' "$target" >> {events}
    tries=0
    while [ "$(grep -c '^start quick-' {events})" -lt 2 ] && [ "$tries" -lt 40 ]; do
      sleep 0.1
      tries=$((tries + 1))
    done
    printf 'end %s\n' "$target" >> {events}
    echo "ssh: connect to host $target port 22: Connection refused" >&2
    exit 255
    ;;
esac
case "$*" in
  *albedo_gather.py*) [ -e {gather_down} ] && exit 1 ;;
  *namespace.state.originals/*) \
[ -e {home}/corrupt-snapshot ] && echo truncated && exit 0 ;;
  *.part.*) [ -e {slow} ] && sleep 3 ;;
esac
path={path}
home={home}
case "$target" in
  oldhost) path={old}:$path; home={old} ;;
  bootstrap) path={bootstrap}:$path; home={bootstrap} ;;
esac
pythonpath=
if [ -d "$home/pythonpath" ]; then pythonpath="$home/pythonpath"; fi
exec env -i HOME="$home" PATH="$path" PYTHONPATH="$pythonpath" \
SHELL={bin}/loginsh /bin/sh -c "$*"
"""

# A login shell whose "profile" greets on stdout and stderr, as many do, and
# sources nothing else: /etc/profile would put the system python ahead of the
# fake host's. Every scenario runs through it, so a greeting must never reach
# a framed stream, nor the daemon's log.
LOGIN_SHELL = """#!/bin/sh
if [ "$1" = -l ]; then
  shift
  echo "welcome to the fake host"
  echo "you have no mail" >&2
fi
exec /bin/sh "$@"
"""

# Record local helper requests, not just launches: startup discovery uses the
# same script as termination, and the serving helper handles many stops.
LOCAL_PYTHON = """#!{python}
import io
import json
import os
import runpy
import sys
from pathlib import Path

if len(sys.argv) < 3 or Path(sys.argv[2]).name != 'albedo_signal.py':
    os.execv({python!r}, [{python!r}, *sys.argv[1:]])

class Requests(io.TextIOBase):
    def readline(self):
        line = sys.__stdin__.readline()
        with open({signals!r}, 'a') as log:
            log.write(line)
        return line

    def unsupported(self, operation):
        with open({signals!r}, 'a') as log:
            print(json.dumps(dict(unsupported_stdin=operation)), file=log)
        raise AssertionError('unrecorded stdin access: ' + operation)

    def read(self, *args):
        return self.unsupported('read')

    @property
    def buffer(self):
        return self.unsupported('buffer')

sys.argv = sys.argv[2:]
if sys.argv[1:] not in (['-'], ['--serve']):
    with open({signals!r}, 'a') as log:
        print(sys.argv[1], file=log)
sys.stdin = Requests()
sys.path.insert(0, str(Path(sys.argv[0]).parent))
runpy.run_path(sys.argv[0], run_name='__main__')
"""


def write(path: Path, content: str) -> None:
    """Install an executable script, replacing any earlier one atomically.

    The wrappers under the class's shared local-bin are rewritten for each
    test while an earlier test's ssh may still be running the old file.
    Writing through it in place fails with ETXTBSY; a rename does not.
    """
    staged = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    staged.write_text(content)
    staged.chmod(0o755)
    os.replace(staged, path)


def processes(*needles: str, script: str | None = None) -> list[int]:
    """Pids whose command line holds every needle, optionally running a script."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if all(needle in line for needle in needles)
        # A shell's single -c argument can contain the complete bridge command.
        # Only the interpreter has the script itself as an argv element.
        and (
            script is None
            or (
                # macOS framework builds run as .../MacOS/Python.
                Path(line.split(None, 2)[1])
                .name.lower()
                .startswith(("python", "albedo-"))
                and any(
                    Path(arg).name == script
                    for arg in shlex.split(line.split(None, 1)[1])[1:]
                )
            )
        )
    ]


def wait_for(
    predicate: Callable[[], Any],
    timeout: float = 15,
    message: str = "condition not met",
) -> Any:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError(message)


# A live job keeps an idle kernel from being released between turns, as a
# user's running work does.
HOLD = "hold = run('sleep', '120')\n"


# exclusive: sets daemon PATH for loopback SSH and local Python wrappers; each
# test points the wrappers at a fake host of its own
@exclusive_class
class RemoteKernelTests(unittest.TestCase):
    bootstrap: Path
    gather_down: Path
    legacy_source: str
    legacy_bundle_file: Path
    writer: Path
    current_writer: str
    uv_down: Path
    remote_home: Path
    ssh_log: Path
    mux: Path
    local_signals: Path
    down: Path
    slow_stage: Path
    linked_events: Path
    barrier: Path
    release_probe: Path
    probe_started: Path

    def test_remote_workspaces_refuse_files_before_saving_but_still_accept_images(
        self,
    ) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {
                    "kind": "message",
                    "text": "read this [Paste #1, +150 lines]",
                    "pastes": ["\n".join(f"line {n}" for n in range(150))],
                    "files": [{"name": "notes.txt", "data": "aGVsbG8="}],
                },
                method="PUT",
            )
        self.assertEqual(caught.exception.code, 400)
        problem = json.loads(caught.exception.read())
        self.assertEqual(problem["code"], "attachment_workspace_unsupported")
        self.assertFalse((self.app.home / "pastes" / session).exists())
        self.assertEqual(self.app.provider.requests, [])
        self.app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {
                "kind": "message",
                "text": "look at this",
                "images": [
                    {
                        "mime_type": "image/png",
                        "data": base64.b64encode(png(1, 1)).decode(),
                    }
                ],
            },
            method="PUT",
        ).close()
        self.app.idle(session)
        self.assertTrue(self.app.provider.requests)

    def setUp(self) -> None:
        self.cells = []

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        def prepare(app: Albedo) -> None:
            # The fake host's logs and switches are this test's; the
            # wrappers on the daemon's PATH are rewritten to point here.
            root = Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            # The daemon remembers the host's home, so it stays the daemon's.
            self.remote_home = app.root / "remote-home"
            self.remote_home.mkdir(exist_ok=True)
            self.ssh_log = root / "ssh.log"
            self.local_signals = root / "local-signals.jsonl"
            self.down = root / "fakehost-down"
            self.release_probe = root / "release-probe"
            self.probe_started = root / "probe-started"
            self.slow_stage = root / "slow-stage"
            self.gather_down = root / "gather-down"
            self.linked_events = root / "linked-events.log"
            self.barrier = root / "linked-barrier"
            self.mux = root / "cm-muxed"
            real = shutil.which("python3") or sys.executable
            local, remote, old = (
                app.root / "local-bin",
                root / "remote-bin",
                root / "old-bin",
            )
            for directory in (local, remote, old):
                directory.mkdir(exist_ok=True)
            self.bootstrap = root / "bootstrap"
            self.bootstrap.mkdir()
            write(
                local / "ssh",
                FAKE_SSH.format(
                    log=self.ssh_log,
                    bin=remote,
                    old=old,
                    bootstrap=self.bootstrap,
                    home=self.remote_home,
                    down=self.down,
                    gather_down=self.gather_down,
                    release=self.release_probe,
                    probe_started=self.probe_started,
                    slow=self.slow_stage,
                    events=self.linked_events,
                    barrier=self.barrier,
                    mux=self.mux,
                    path=shlex.quote(f"{remote}{os.pathsep}{app.daemon.env['PATH']}"),
                ),
            )
            write(
                local / "python3",
                LOCAL_PYTHON.format(signals=str(self.local_signals), python=real),
            )
            write(remote / "loginsh", LOGIN_SHELL)
            os.symlink(real, remote / "python3")
            ssh_config = app.root / "user-home" / ".ssh"
            ssh_config.mkdir(exist_ok=True)
            (ssh_config / "config").write_text(
                "Host configured-box\n  User someone\nHost *\n"
                "  ServerAliveInterval 30\n"
                "Include extra.conf\n"
            )
            (ssh_config / "extra.conf").write_text("Host included-box other-*\n")
            (ssh_config / "known_hosts").write_text(
                "known-box,100.64.0.9 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI\n"
                "|1|hashed=|hashed= ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI\n"
            )
            write(
                old / "uname",
                '#!/bin/sh\n[ "$1" = -m ] && echo unsupported || echo Linux\n',
            )
            write(old / "python3", "#!/bin/sh\necho 3.9\n")
            # Emulate a host with an old system interpreter on a supported CPU.
            write(
                self.bootstrap / "uname",
                '#!/bin/sh\n[ "$1" = -m ] && echo x86_64 || echo Linux\n',
            )
            write(self.bootstrap / "python3", "#!/bin/sh\necho 3.9\n")
            self.uv_down = app.root / "uv-down"
            self.uv_down.unlink(missing_ok=True)
            app.daemon.env["UV_TEST_RELEASE_UNAVAILABLE_FILE"] = str(self.uv_down)
            app.daemon.env["ALBEDO_KERNEL_PYTHON"] = str(local / "python3")
            app.daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
            app.daemon.env["PATH"] = f"{local}{os.pathsep}{app.daemon.env['PATH']}"

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.project = Path(tempfile.mkdtemp(prefix="proj-", dir=self.remote_home))

    @exclusive
    def test_an_idle_remote_visit_saves_and_releases_its_local_kernel(self) -> None:
        self.app.restart(
            prepare=lambda app: app.env.update(
                ALBEDO_REMOTE_IDLE_SECONDS="3",
                ALBEDO_IDLE_SECONDS="8",
                ALBEDO_KERNEL_SPARES="0",
                ALBEDO_KERNEL_ZYGOTE="0",
            )
        )
        session = self.app.session()
        result = self.cell(
            session,
            "import os, sys\n"
            "rem = await remote.connect('fakehost', python=sys.executable, "
            "modules=['run'])\n"
            "sentinel = 41\nos.getpid()",
        )
        kernel = int(result["value"])
        self.app.restart()
        wait_until(
            lambda: not alive(kernel), 30, "idle remote visit kept its kernel alive"
        )
        state = self.app.home / "kernels" / f"{session}.state"
        self.assertTrue(state.exists())
        restored = self.cell(session, "(sentinel, rem.closed)")
        self.assertEqual(restored["value"], "(41, True)")
        closed = self.cell(session, "await rem.read('/unused')")
        self.assertEqual(closed["status"], "error")
        self.assertIn("minutes idle; connect again", closed["output"])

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

    def host(self, target: str) -> dict[str, Any]:
        query = urllib.parse.urlencode({"target": target})
        with self.app.api("/hosts?" + query) as response:
            [host] = json.load(response)["items"]
        self.assertEqual(host["target"], target)
        return host

    def group(self, workspace: Path | str) -> dict[str, Any]:
        query = urllib.parse.urlencode({"workspace": str(workspace)})
        with self.app.api(f"/extensions/links/groups?{query}") as response:
            return json.load(response)

    def merge(self, workspace: Path | str, other: Path | str) -> dict[str, Any]:
        group = self.group(workspace)["configuration_resource"]
        target = self.group(other)["configuration_resource"]
        with self.app.api(
            group["url"],
            {"other_workspace": str(other), "other_etag": target["etag"]},
            headers={"If-Match": group["etag"]},
        ) as response:
            return json.load(response)

    def cell(
        self, session: str, code: str, *, during: Callable[[], Any] | None = None
    ) -> dict[str, Any]:
        """Run one cell through a model turn and return its tool result."""
        self.cells.append(code)
        self.app.prompt(session, "run it").close()
        if during:
            during()
        self.app.idle(session, timeout=60)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        return results[-1]

    def test_capture_answers_while_remote_readiness_probe_is_held(self) -> None:
        session = self.create(f"held:{self.project}")["id"]
        submitted = time.monotonic()
        self.app.prompt(session, "run it").close()
        # The probe stays held until released, so a request queued behind it
        # never answers; the bound leaves a loaded host room.
        self.assertLess(time.monotonic() - submitted, 10)
        wait_for(
            self.probe_started.exists,
            message="remote readiness probe did not start",
        )
        # StartQueued is waiting in the fake SSH probe. Capture must still
        # answer from the actor rather than waiting behind that probe.
        started = time.monotonic()
        with self.app.api(f"/sessions/{session}?tail=0") as response:
            self.assertEqual(response.status, 200)
            response.read()
        self.assertLess(time.monotonic() - started, 10)
        self.release_probe.touch()
        self.app.idle(session, timeout=60)

    def test_remote_calls_reach_the_session_hooks(self) -> None:
        with self.app.api("/settings/extensions") as response:
            validator = response.getheader("ETag")
            response.read()
        self.app.api(
            "/settings/extensions",
            {"defaults": {"hooks": True}},
            method="PATCH",
            headers={"If-Match": validator},
        ).close()
        deny = {"type": "command", "command": "echo DENIED >&2; exit 2"}
        hooks = {"PreToolUse": [{"matcher": "^(Bash|Write)$", "hooks": [deny]}]}
        (self.app.home / "hooks.json").write_text(json.dumps({"hooks": hooks}))
        # A remote kernel's own run() reports through the relayed host call.
        remote = self.create(f"fakehost:{self.project}")["id"]
        result = self.cell(
            remote,
            (
                "try:\n    run('touch', 'forbidden')\nexcept PermissionError as e:\n"
                "    print(e)"
            ),
        )
        self.assertIn("DENIED", result["output"], result)
        self.assertFalse((self.project / "forbidden").exists())
        # rem.write crosses ssh from this kernel and reports as files.write.
        local = self.create(str(self.app.workspace))["id"]
        result = self.cell(
            local,
            f"rem = await remote.connect('fakehost:{self.project}')\n"
            "try:\n    await rem.write('written', 'x')\n"
            "except PermissionError as e:\n    print(e)",
        )
        self.assertIn("DENIED", result["output"], result)
        self.assertFalse((self.project / "written").exists())

    def test_a_remote_kernel_runs_in_the_remote_folder_from_the_staged_bundle(
        self,
    ) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        result = self.cell(
            session,
            (
                "import os, albedo_bundle\n"
                "(os.getcwd(), os.environ['HOME'], str(albedo_bundle.ROOT))"
            ),
        )
        self.assertEqual(result["status"], "ok", result)
        cwd, home, bundle = eval(result["value"])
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

    def test_remote_kernel_preserves_pythonpath_after_locked_dependencies(self) -> None:
        ambient = self.remote_home / "pythonpath"
        ambient.mkdir()
        (ambient / "dill.py").write_text(
            "raise RuntimeError('ambient dill was loaded')\n"
        )
        (ambient / "ambient_fixture.py").write_text("value = 'project import'\n")
        session = self.create(f"fakehost:{self.project}")["id"]
        result = self.cell(
            session,
            "import sys, dill, ambient_fixture\n"
            "from pathlib import Path\n"
            "assert Path(dill.__file__).is_relative_to(sys.prefix), dill.__file__\n"
            "(ambient_fixture.value, (await run('printenv', "
            "'PYTHONPATH').text()).strip())",
        )
        self.assertEqual(result["status"], "ok", result)
        self.assertEqual(result["value"], repr(("project import", str(ambient))))

    def test_remote_kernel_bundled_pydantic_v2_is_available_in_cells(self) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        result = self.cell(
            session,
            "import sys\n"
            "from pathlib import Path\n"
            "import pydantic\n"
            "from pydantic import BaseModel, Field, ValidationError\n"
            "assert pydantic.VERSION.startswith('2.'), pydantic.VERSION\n"
            "assert Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()),"
            " pydantic.__file__\n"
            "class Item(BaseModel):\n"
            "    name: str\n"
            "    count: int = Field(ge=0)\n"
            "item = Item(name='widget', count='3')\n"
            "print(item.model_dump_json())\n"
            "try:\n"
            "    Item(name='x', count=-1)\n"
            "except ValidationError as error:\n"
            "    print('validation:', error.errors()[0]['type'])",
        )
        self.assertEqual(result["status"], "ok", result)
        self.assertIn('{"name":"widget","count":3}', result["output"])
        self.assertIn("validation: greater_than_equal", result["output"])
        reused = self.cell(session, "print(item.name, item.count)")
        self.assertEqual(reused["status"], "ok", reused)
        self.assertIn("widget 3", reused["output"])

    # exclusive: needs the daemon's first visit to the host
    @exclusive
    def test_a_first_visit_says_it_is_copying_the_kernel(self) -> None:
        self.slow_stage.touch()  # each copy of the bundle takes 3 s
        session = self.create(f"fakehost:{self.project}")["id"]
        seen = set()

        def watch() -> None:
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                with self.app.api(f"/sessions/{session}?tail=0") as response:
                    kernel = json.load(response)["kernel"]
                seen.add(kernel["stage"])
                if kernel["state"] == "attached":
                    return
                time.sleep(0.2)

        result = self.cell(session, "1", during=watch)
        self.assertEqual(result["status"], "ok", result)
        self.assertIn("staging", seen)

    @exclusive
    def test_a_remote_kernel_outlives_a_daemon_restart(self) -> None:
        session = self.create(f"bootstrap:{self.project}")["id"]
        first = self.cell(
            session,
            HOLD + "import os, sys\nsurvivor = 41\n(sys.executable, os.getpid())",
        )
        self.assertEqual(first["status"], "ok", first)
        executable, pid = ast.literal_eval(first["value"])

        def lose_preparation_cache(_app: Albedo) -> None:
            # The recorded interpreter can still serve the live kernel. A
            # fresh probe cannot recover it through the environment selector.
            (Path(executable).parent.parent / ".ready").unlink()
            self.uv_down.touch()
            self.gather_down.touch()
            self.ssh_log.write_text("")

        self.app.restart(crash=True, prepare=lose_preparation_cache)
        after = self.cell(
            session, "survivor += 1\n(survivor, sys.executable, os.getpid())"
        )
        self.assertEqual(after["status"], "ok", after)
        self.assertEqual(ast.literal_eval(after["value"]), (42, executable, pid))
        self.assertNotIn("albedo_remote_env.py", self.ssh_log.read_text())

    @exclusive
    def test_an_ssh_upgrade_archives_the_original_in_the_daemon_home(self) -> None:
        def legacy_writer(app: Albedo) -> None:
            launcher, bundle = editable_daemon(app.root)
            app.env["ALBEDO_DAEMON"] = str(launcher)
            self.writer = bundle / "albedo_state.py"
            self.current_writer = self.writer.read_text()
            self.writer.write_text(
                self.current_writer.replace(
                    '"writer_python": sys.implementation.cache_tag,', ""
                )
            )

        self.app.restart(prepare=legacy_writer)
        session = self.create(f"fakehost:{self.project}")["id"]
        old = self.cell(
            session, HOLD + "import os\nvalue = 42\nf = lambda: 17\nos.getpid()"
        )
        self.assertEqual(old["status"], "ok", old)
        self.app.restart(
            crash=True, prepare=lambda _: self.writer.write_text(self.current_writer)
        )
        corrupt = self.remote_home / "corrupt-snapshot"
        corrupt.touch()
        with self.app.api(f"/sessions/{session}/kernel/upgrade", {}) as response:
            failed = json.load(response)
        self.assertEqual(failed["state"], "failed", failed)
        self.assertEqual(failed["stopped_jobs"], [])
        alive = self.cell(session, "(f(), os.getpid())")
        self.assertEqual(ast.literal_eval(alive["value"]), (17, int(old["value"])))
        archive = self.app.home / "kernels" / f"{session}.state.originals"
        self.assertEqual(list(archive.iterdir()), [])

        corrupt.unlink()
        with self.app.api(f"/sessions/{session}/kernel/upgrade", {}) as response:
            result = json.load(response)
        self.assertEqual(len(result["stopped_jobs"]), 1, result)
        after = self.cell(session, "(value, 'f' in globals(), os.getpid())")
        self.assertEqual(after["status"], "ok", after)
        value, restored_function, pid = ast.literal_eval(after["value"])
        self.assertEqual((value, restored_function), (42, False))
        self.assertNotEqual(pid, int(old["value"]))
        self.assertIn(
            f"cat < {self.remote_home}/.albedo-remote/run/", self.ssh_log.read_text()
        )
        (original,) = archive.glob("*.state")
        data = original.read_bytes()
        self.assertEqual(original.stem, hashlib.sha256(data).hexdigest())
        envelope = pickle.loads(data)
        self.assertNotIn("writer_python", envelope)
        self.assertIn("f", envelope["names"])

    @exclusive
    def test_a_legacy_kernel_survives_failed_provisioning_and_can_be_deleted(
        self,
    ) -> None:
        def prepare_legacy(app: Albedo) -> None:
            launcher, bundle = editable_daemon(app.root)
            app.env["ALBEDO_DAEMON"] = str(launcher)
            # The staged bundle carries a marker the daemon's bundle is
            # restored without below, so the surviving kernel's build is an
            # older one the daemon will try (and fail) to replace.
            self.legacy_bundle_file = bundle / "albedo_bundle.py"
            self.legacy_source = self.legacy_bundle_file.read_text()
            with self.legacy_bundle_file.open("a") as source:
                source.write(MARKER)

        # A legacy kernel is old code already running when a new daemon
        # arrives: it has no prepared environment and no recorded launch.
        # Launching the *current* kernel on the bare host interpreter does
        # not simulate that (its first frame needs the managed environment's
        # Pydantic), so start a normal kernel here and manufacture the
        # legacy record shape below, before the crash restart.
        self.app.restart(prepare=prepare_legacy)
        session = self.create(f"fakehost:{self.project}")["id"]
        first = self.cell(
            session,
            HOLD + "import os\nsurvivor = 41\nos.getpid()",
        )
        self.assertEqual(first["status"], "ok", first)
        staged = self.remote_home / ".albedo-remote"
        (legacy_environment,) = staged.glob("*.env")
        (run_dir,) = (staged / "run").iterdir()

        def deny_provisioning(_app: Albedo) -> None:
            # The legacy shape: no prepared environment to reuse and no
            # recorded launch to reattach through, and provisioning a new
            # environment is refused (the fixture uv release is down). The
            # surviving kernel must still be reached by the host-only
            # bridge helpers, which run on the host's bare `python3`.
            self.legacy_bundle_file.write_text(self.legacy_source)
            shutil.rmtree(legacy_environment)
            (run_dir / "bridge-launch").unlink(missing_ok=True)
            self.uv_down.touch()

        self.app.restart(crash=True, prepare=deny_provisioning)
        refused = self.warm("fakehost")
        self.assertEqual(refused["state"], "unsupported", refused)
        self.assertIn("fixture uv release unavailable", str(refused))
        with self.app.api(f"/sessions/{session}/kernel/upgrade", {}) as response:
            upgrade = json.load(response)
        self.assertEqual(upgrade["state"], "failed", upgrade)
        self.assertIn("fixture uv release unavailable", str(upgrade))
        self.assertEqual(upgrade["stopped_jobs"], [], upgrade)

        after = self.cell(
            session,
            (
                "check = await run('printf', 'alive').text()\n"
                "(survivor, os.getpid(), check)"
            ),
        )
        self.assertEqual(after["status"], "ok", after)
        self.assertEqual(after["value"], f"(41, {first['value']}, 'alive')")

        with self.app.api(f"/sessions/{session}/configuration") as response:
            response.read()
            revision = response.headers["ETag"]
        with self.app.api(
            f"/sessions/{session}",
            method="DELETE",
            headers={"If-Match": revision},
        ) as response:
            self.assertEqual(json.load(response)["state"], "complete")
        self.assertFalse(run_dir.exists())
        self.assertIn("albedo_signal.py", self.ssh_log.read_text())

    @exclusive
    def test_a_remote_kernel_survives_its_bridge_dying_then_a_restart_with_ssh_down(
        self,
    ) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        first = self.cell(session, HOLD + "import os\nsurvivor = 41\nos.getpid()")
        (bridge,) = processes(
            f"{self.remote_home}/.albedo-remote/", script="albedo_bridge.py"
        )

        def kill_bridge() -> None:
            time.sleep(1)
            os.kill(bridge, signal.SIGKILL)

        # The bridge dies mid-cell: the daemon reattaches over ssh and the
        # cell finishes in the same kernel.
        slept = self.cell(
            session,
            "import threading\nthreading.Event().wait(3)\nprint('woke')\nos.getpid()",
            during=kill_bridge,
        )
        self.assertEqual(slept["status"], "ok", slept)
        self.assertEqual(slept["output"].strip(), "woke")
        self.assertEqual(slept["value"], first["value"])
        bridges = [
            line
            for line in self.ssh_log.read_text().splitlines()
            if "albedo_bridge.py" in line
        ]
        self.assertGreaterEqual(len(bridges), 2, "the reattach did not go over ssh")
        # Then the daemon crashes while ssh is down, which comes back shortly
        # after the next turn starts, while the startup attach and the turn's
        # own attach are still retrying. The cell reaches the same kernel.
        self.down.touch()
        self.app.restart(crash=True)
        after = self.cell(
            session,
            "survivor += 1\n(survivor, os.getpid())",
            during=lambda: threading.Timer(1, self.down.unlink).start(),
        )
        self.assertEqual(after.get("status"), "ok", after)
        self.assertEqual(after["value"], f"(42, {first['value']})")

    # exclusive: asserts the host's home has no ~/.albedo, which other tests leave
    @exclusive
    def test_a_remote_sessions_memory_is_the_daemons_and_links_with_a_local_one(
        self,
    ) -> None:
        remote = f"fakehost:{self.project}"
        session = self.create(remote)["id"]
        result = self.cell(
            session,
            "memory.append('the gate runs on fakehost')\nimport sys\n"
            "from pathlib import Path\n"
            "assert sys.prefix != sys.base_prefix\n"
            "sys.orig_argv[0] == str(Path(sys.prefix, 'bin', 'albedo-kernel'))",
        )
        self.assertEqual(result.get("value"), "True", result)
        written = memory_dir(self.app.home, remote) / "memory.md"
        self.assertEqual(written.read_text(), "the gate runs on fakehost\n")
        self.assertFalse((self.remote_home / ".albedo").exists())

        # The same project checked out here, linked: it reads the remote one.
        checkout = self.project.parent / f"checkout-{self.project.name}"
        checkout.mkdir()
        local = self.create(str(checkout))["id"]
        merged = self.merge(checkout, remote)
        self.assertIn(remote, merged["resource"]["value"]["members"])
        found = self.cell(local, "print(memory.grep('gate'))")
        self.assertIn(f"[{remote}] memory.md:1: the gate runs", found["output"])

    def test_a_linked_remote_folder_is_checked_on_its_host(self) -> None:
        checkout = self.project.parent / f"checkout-{self.project.name}"
        checkout.mkdir()
        self.create(str(checkout))

        def presence() -> dict[str, dict[str, Any]]:
            return {
                item["workspace"]: item for item in self.group(checkout)["presence"]
            }

        present = f"fakehost:{self.project}"
        missing = f"fakehost:{self.remote_home}/missing"
        for member in (present, missing, "gone:/srv/app"):
            self.merge(checkout, member)
        found = presence()
        self.assertTrue(found[present]["exists"])
        self.assertFalse(found[missing]["exists"])
        self.assertEqual(found["gone:/srv/app"]["host"]["state"], "unreachable")
        self.assertIn(
            "Connection refused", found["gone:/srv/app"]["host"]["detail"]["detail"]
        )

        # A host that stops answering is not a gone folder.
        self.down.touch()
        found = presence()
        self.assertIsNone(found[present]["exists"])
        self.assertIsNone(found[missing]["exists"])
        with self.app.api("/hosts/fakehost/probe", {}) as response:
            self.assertEqual(response.status, 202)
        deadline = time.monotonic() + 15
        while (
            self.host("fakehost")["state"] == "probing" and time.monotonic() < deadline
        ):
            time.sleep(0.05)
        found = presence()
        self.assertEqual(found[present]["host"]["state"], "unreachable")
        self.assertEqual(found[missing]["host"]["state"], "unreachable")
        self.down.unlink()
        with self.app.api("/hosts/fakehost/probe", {}) as response:
            self.assertEqual(response.status, 202)
        deadline = time.monotonic() + 15
        while (
            self.host("fakehost")["state"] == "probing" and time.monotonic() < deadline
        ):
            time.sleep(0.05)
        self.assertEqual(self.host("fakehost")["state"], "ready")

        # A session opening with the host's probe fresh is told what is gone.
        self.cell(self.create(str(checkout))["id"], "1")
        instructions = system_prompt(self.provider.requests[-1]["request"])
        self.assertIn(f"{missing} (its folder is gone)", instructions)
        self.assertNotIn(f"{present} (its folder is gone)", instructions)

    def test_linked_hosts_are_checked_side_by_side(self) -> None:
        checkout = self.project.parent / f"quick-checkout-{self.project.name}"
        checkout.mkdir()
        self.create(str(checkout))

        for host in ("quick-a", "quick-b"):
            self.merge(checkout, f"{host}:/srv")
        # Both probes must start before either one finishes; this proves the
        # presence checks are concurrent without assuming a process duration.
        self.linked_events.unlink(missing_ok=True)
        self.barrier.touch()
        # Setup probes cache refused hosts for five seconds; let those entries
        # expire so this measured request starts both fresh barrier probes.
        time.sleep(5.2)
        rows = [
            item
            for item in self.group(checkout)["presence"]
            if item["workspace"] != str(checkout)
        ]
        events = self.linked_events.read_text(encoding="utf-8").splitlines()
        starts = [
            index for index, event in enumerate(events) if event.startswith("start ")
        ]
        ends = [index for index, event in enumerate(events) if event.startswith("end ")]
        self.assertEqual(len(starts), 2, events)
        self.assertEqual(len(ends), 2, events)
        self.assertLess(max(starts), min(ends), events)
        self.assertEqual([row["host"]["state"] for row in rows], ["unreachable"] * 2)

    def test_a_remote_home_is_resolved_and_stored_absolute(self) -> None:
        created = self.create(f"fakehost:~/{self.project.name}")
        self.assertEqual(created["workspace"], f"fakehost:{self.project}")
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.create(f"gone:~/{self.project.name}")
        self.assertEqual(refused.exception.code, 503)
        self.assertIn("Connection refused", refused.exception.read().decode())

    def test_an_old_remote_python_boots_a_kernel_using_the_managed_environment(
        self,
    ) -> None:
        session = self.create(f"bootstrap:{self.project}")["id"]
        result = self.cell(
            session,
            "import os, sys\n"
            "assert sys.base_prefix != sys.prefix\n"
            "(os.environ['HOME'], os.getcwd())",
        )
        self.assertEqual(
            result.get("value"), repr((str(self.bootstrap), str(self.project))), result
        )
        self.assertTrue((self.bootstrap / "installed").is_file())
        self.uv_down.touch()
        reprobed = self.warm("bootstrap")
        self.assertEqual(reprobed["state"], "ready", reprobed)

    def warm(self, host: str) -> dict[str, Any]:
        with self.app.api(f"/hosts/{host}/probe", {}) as response:
            self.assertEqual(response.status, 202)
            observation = json.load(response)
        deadline = time.monotonic() + 15
        while observation["state"] == "probing" and time.monotonic() < deadline:
            time.sleep(0.05)
            observation = self.host(host)
        self.assertNotEqual(observation["state"], "probing", observation)
        return observation

    def test_hosts_report_what_ssh_found(self) -> None:
        ready = self.warm("fakehost")
        self.assertEqual(ready["state"], "ready", ready)
        self.assertEqual(ready["home"], str(self.remote_home))
        self.assertTrue(ready["os"] and ready["architecture"])
        old = self.warm("oldhost")
        self.assertEqual(old["state"], "unsupported", old)
        self.assertIn("unsupported", old["detail"]["detail"])
        self.assertEqual(self.warm("locked")["state"], "needs_auth")
        self.assertEqual(self.warm("gone")["state"], "unreachable")
        # A host whose ssh config names a ControlPath rides that master, so the
        # user's own ssh and albedo share one sign-in.
        self.assertEqual(self.warm("muxed")["state"], "ready")
        muxed = [
            line
            for line in self.ssh_log.read_text().splitlines()
            if " muxed " in line and "-G" not in line
        ]
        self.assertTrue(muxed)
        for line in muxed:
            self.assertIn(f"ControlPath={self.mux} ", line)
            self.assertIn("ControlPersist=1800 ", line)
        self.assertEqual(self.host("fakehost")["state"], "ready")

        # A bracketed IPv6 host travels percent-encoded in the probe's path and
        # is probed as itself, the same host a target query names.
        with self.app.api("/hosts/%5B::1%5D/probe", {}) as response:
            self.assertEqual(response.status, 202)
            self.assertEqual(json.load(response)["target"], "[::1]")
        self.host("[::1]")

        # A turn at a host that needs a sign-in waits with ssh's words, and
        # the host names the control path the tui's sign-in opens.
        session = self.create("locked:/srv/app")["id"]
        with self.app.prompt(session, "hello") as response:
            input_id = json.load(response)["id"]
        receipt = None
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            with self.app.api(f"/sessions/{session}/inputs/{input_id}") as response:
                receipt = json.load(response)
            if receipt["blocking_reason"]:
                break
            time.sleep(0.05)
        if receipt is None:
            self.fail("no receipt returned before deadline")
        self.assertEqual(receipt["delivery"], "pending", receipt)
        self.assertIn("Permission denied", receipt["blocking_reason"]["detail"])
        host = self.host("locked")
        self.assertEqual(host["state"], "needs_auth", host)
        self.assertTrue(host["authentication"]["control_path"].endswith("/%C"), host)

    @exclusive
    def test_a_remote_kernel_is_ended_on_its_host_never_here(self) -> None:
        session = self.create(f"fakehost:{self.project}")["id"]
        started = self.cell(
            session,
            "import asyncio\njob = run('sleep', '7777')\nawait asyncio.sleep(0.5)\n"
            "print(json.dumps([os.getpid(), os.getpgrp()]))",
        )
        self.assertEqual(started["status"], "ok", started)
        remote_pids = set(json.loads(started["output"]))
        job_pids = processes("sleep 7777")
        self.assertTrue(job_pids)
        remote_pids.update(job_pids)
        elsewhere = Path(tempfile.mkdtemp(prefix="elsewhere-", dir=self.remote_home))
        with self.app.api(f"/sessions/{session}/configuration") as response:
            response.read()
            revision = response.headers["ETag"]
        self.app.api(
            f"/sessions/{session}/workspace",
            {
                "workspace": f"fakehost:{elsewhere}",
                "family_revision": self.app.family_revision(session),
            },
            method="POST",
            headers={"If-Match": revision},
        ).close()
        deadline = time.monotonic() + 15
        while processes("sleep 7777") and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertFalse(processes("sleep 7777"))
        remote_ladder = [
            line
            for line in self.ssh_log.read_text().splitlines()
            if "albedo_signal.py" in line
        ]
        self.assertTrue(remote_ladder, "the kernel was not ended over ssh")
        requests = (
            self.local_signals.read_text().splitlines()
            if self.local_signals.exists()
            else []
        )
        for line in requests:
            message = json.loads(line)
            request = message.get("request", message)
            if "discover" in request:
                self.assertEqual(set(request), {"discover", "known"}, request)
                continue
            self.assertIn("targets", request)
            self.assertLessEqual(set(request), {"targets", "term_ms", "kill_ms"})
            for target in request["targets"]:
                self.assertLessEqual(set(target), {"pid", "pgid", "leader", "label"})
                operands = [target[key] for key in ("pid", "pgid") if key in target]
                self.assertTrue(
                    any(type(operand) is int and operand > 1 for operand in operands),
                    target,
                )
                self.assertTrue(
                    remote_pids.isdisjoint(operands),
                    request,
                )

    def test_jobs_started_over_a_remote_connection_are_listed_like_local_ones(
        self,
    ) -> None:
        session = self.create(str(self.app.workspace))["id"]
        started = self.cell(
            session,
            "import asyncio\n"
            "rem = await remote.connect('fakehost')\n"
            "fallback = await remote.connect('oldhost')\n"
            "rem.run('sleep', '8881')\n"
            "fallback.run('sleep', '6')\n"
            "await asyncio.sleep(1)",
        )
        self.assertEqual(started["status"], "ok", started)
        kernel = json.load(self.app.api(f"/sessions/{session}?tail=0"))["kernel"]
        self.assertEqual(kernel["live_job_count"], 2, kernel)
        running = {job["command"]: job for job in kernel["running_jobs"]}
        self.assertEqual(sorted(running), ["sleep 6", "sleep 8881"], kernel)
        for job in running.values():
            self.assertLess(abs(job["started_at"] - time.time() * 1000), 60_000)
        with self.app.api(f"/extensions/run/sessions/{session}/jobs") as response:
            page = json.load(response)["page"]
        self.assertEqual(page["summary"], "2 background jobs running")
        self.assertEqual(
            sorted(row["text"] for row in page["rows"]),
            ["sleep 6 · <1 min", "sleep 8881 · <1 min"],
        )
        ended = self.cell(session, "await rem.close()\nawait asyncio.sleep(1)")
        self.assertEqual(ended["status"], "ok", ended)
        kernel = json.load(self.app.api(f"/sessions/{session}?tail=0"))["kernel"]
        self.assertNotIn(
            "sleep 8881", [job["command"] for job in kernel["running_jobs"]]
        )

    def test_remote_background_jobs_can_be_stopped_through_run_api(self) -> None:
        session = self.create(str(self.app.workspace))["id"]
        started = self.cell(
            session,
            "import asyncio\n"
            "rem = await remote.connect('fakehost')\n"
            "fallback = await remote.connect('oldhost')\n"
            "rem_job = rem.run('sleep', '8892')\n"
            "fallback_job = fallback.run('sleep', '8893')\n"
            "await asyncio.sleep(1)",
        )
        self.assertEqual(started["status"], "ok", started)

        def cleanup() -> None:
            with contextlib.suppress(Exception):
                self.cell(
                    session,
                    "try:\n"
                    "    await rem_job.stop()\n"
                    "except Exception:\n"
                    "    pass\n"
                    "try:\n"
                    "    await fallback_job.stop()\n"
                    "except Exception:\n"
                    "    pass\n"
                    "try:\n"
                    "    await rem.close()\n"
                    "except Exception:\n"
                    "    pass\n"
                    "try:\n"
                    "    await fallback.close()\n"
                    "except Exception:\n"
                    "    pass\n",
                )
            for pid in processes("sleep 8892") + processes("sleep 8893"):
                with contextlib.suppress(OSError):
                    os.kill(pid, signal.SIGKILL)

        self.addCleanup(cleanup)

        kernel = json.load(self.app.api(f"/sessions/{session}?tail=0"))["kernel"]
        self.assertEqual(kernel["live_job_count"], 2, kernel)
        running = {job["command"]: job for job in kernel["running_jobs"]}
        self.assertEqual(sorted(running), ["sleep 8892", "sleep 8893"], kernel)
        rem_job_id = running["sleep 8892"]["id"]
        fallback_job_id = running["sleep 8893"]["id"]
        self.assertTrue(wait_for(lambda: processes("sleep 8892"), timeout=5))

        with self.app.api(f"/extensions/run/sessions/{session}/jobs") as response:
            page = json.load(response)["page"]
        self.assertEqual(page["summary"], "2 background jobs running")
        self.assertEqual(
            sorted(row["text"] for row in page["rows"]),
            ["sleep 8892 · <1 min", "sleep 8893 · <1 min"],
        )

        # 3. Stopping an unknown job id still fails with 404
        with self.assertRaises(urllib.error.HTTPError) as missing:
            self.app.api(
                f"/extensions/run/sessions/{session}/jobs/missing/stop",
                method="POST",
            )
        self.assertEqual(missing.exception.code, 404)

        # 1. Stop the kernel-mode remote job through the run service API
        with self.app.api(
            f"/extensions/run/sessions/{session}/jobs/{rem_job_id}/stop",
            method="POST",
        ) as response:
            self.assertEqual(response.status, 200)
            self.assertEqual(json.load(response), {"stopped": rem_job_id})

        wait_for(
            lambda: not processes("sleep 8892"),
            timeout=15,
            message="remote sleep 8892 process did not terminate after stop",
        )

        def rem_cleared_from_kernel() -> bool:
            with self.app.api(f"/sessions/{session}?tail=0") as resp:
                k = json.load(resp)["kernel"]
            ids = [job["id"] for job in k["running_jobs"]]
            return rem_job_id not in ids and k["live_job_count"] == 1

        wait_for(
            rem_cleared_from_kernel,
            timeout=15,
            message="kernel observation did not drop stopped remote job",
        )

        def rem_cleared_from_page() -> bool:
            with self.app.api(f"/extensions/run/sessions/{session}/jobs") as resp:
                p = json.load(resp)["page"]
            ids = [row["id"] for row in p["rows"]]
            return rem_job_id not in ids and p["summary"] == "1 background job running"

        wait_for(
            rem_cleared_from_page,
            timeout=15,
            message="jobs page did not drop stopped remote job",
        )

        # 2. Stop the degraded fallback job through the run service API
        with self.app.api(
            f"/extensions/run/sessions/{session}/jobs/{fallback_job_id}/stop",
            method="POST",
        ) as response:
            self.assertEqual(response.status, 200)
            self.assertEqual(json.load(response), {"stopped": fallback_job_id})

        def fallback_cleared_from_kernel() -> bool:
            with self.app.api(f"/sessions/{session}?tail=0") as resp:
                k = json.load(resp)["kernel"]
            ids = [job["id"] for job in k["running_jobs"]]
            return fallback_job_id not in ids and k["live_job_count"] == 0

        wait_for(
            fallback_cleared_from_kernel,
            timeout=15,
            message="kernel observation did not drop stopped fallback job",
        )

        def fallback_cleared_from_page() -> bool:
            with self.app.api(f"/extensions/run/sessions/{session}/jobs") as resp:
                p = json.load(resp)["page"]
            ids = [row["id"] for row in p["rows"]]
            return fallback_job_id not in ids and p["rows"] == []

        wait_for(
            fallback_cleared_from_page,
            timeout=15,
            message="jobs page did not drop stopped fallback job",
        )

        output = self.cell(session, "fallback_job.tail()")
        self.assertEqual(output["status"], "ok", output)
        self.assertIn(
            "the remote command may still be running",
            output.get("value", "") + output.get("output", ""),
        )

        ended = self.cell(
            session,
            "await rem.close()\nawait fallback.close()\nawait asyncio.sleep(0.5)",
        )
        self.assertEqual(ended["status"], "ok", ended)

    def test_hosts_list_recent_and_configured_hosts_without_probing(self) -> None:
        self.create(f"fakehost:{self.project}")
        with self.app.api("/hosts") as response:
            hosts = json.load(response)["items"]
        targets = [entry["target"] for entry in hosts]
        by_host = {entry["target"]: entry for entry in hosts}
        self.assertEqual(
            targets[:4], ["fakehost", "configured-box", "included-box", "known-box"]
        )
        self.assertNotIn("*", by_host)
        self.assertNotIn("100.64.0.9", by_host)
        self.assertFalse([host for host in by_host if "*" in host])
        # Nothing was probed just to list them.
        self.assertEqual(by_host["configured-box"]["state"], "unknown")
        self.assertIsNone(by_host["configured-box"]["observed_at"])

    def browse(
        self,
        location: Path | str,
        *,
        preview: bool = False,
        include: str | None = None,
    ) -> dict[str, Any]:
        query = {"location": str(location)}
        if preview:
            query["include"] = "preview"
        if include:
            query["include"] = include
        with self.app.api("/workspaces?" + urllib.parse.urlencode(query)) as response:
            return json.load(response)

    def assert_same_answers(self, tree: Path) -> None:
        """Remote and local inspection preserve the same filesystem facts."""
        remote = self.browse(f"fakehost:{tree}", preview=True)
        local = self.browse(tree, preview=True)
        self.assertEqual(remote["directory"], f"fakehost:{tree}")
        self.assertEqual(remote["home"], f"fakehost:{self.remote_home}")
        self.assertEqual(
            [
                {key: row[key] for key in ("name", "vcs", "hidden", "modified_at")}
                for row in remote["items"]
            ],
            [
                {key: row[key] for key in ("name", "vcs", "hidden", "modified_at")}
                for row in local["items"]
            ],
        )
        remote_preview = remote["preview"]
        local_preview = local["preview"]
        for key in ("languages", "more"):
            self.assertEqual(remote_preview[key], local_preview[key])
        self.assertEqual(len(remote_preview["tree"]), len(local_preview["tree"]))
        for remote_row, local_row in zip(
            remote_preview["tree"], local_preview["tree"], strict=True
        ):
            self.assertEqual(
                remote_row["location"], "fakehost:" + local_row["location"]
            )
            self.assertEqual(
                {
                    key: value
                    for key, value in remote_row.items()
                    if key not in {"location", "children"}
                },
                {
                    key: value
                    for key, value in local_row.items()
                    if key not in {"location", "children"}
                },
            )
            self.assertEqual(len(remote_row["children"]), len(local_row["children"]))
            for remote_child, local_child in zip(
                remote_row["children"], local_row["children"], strict=True
            ):
                self.assertEqual(
                    remote_child["location"], "fakehost:" + local_child["location"]
                )
                self.assertEqual(
                    {
                        key: value
                        for key, value in remote_child.items()
                        if key != "location"
                    },
                    {
                        key: value
                        for key, value in local_child.items()
                        if key != "location"
                    },
                )
        remote_repo = remote_preview["repository"]
        local_repo = local_preview["repository"]
        self.assertEqual(remote_repo is None, local_repo is None)
        if remote_repo is not None:
            self.assertEqual(remote_repo["root"], "fakehost:" + local_repo["root"])
            self.assertEqual(
                {key: value for key, value in remote_repo.items() if key != "root"},
                {key: value for key, value in local_repo.items() if key != "root"},
            )

    def make_tree(self, name: str) -> Path:
        tree = self.remote_home / f"{name}-{self.project.name}"
        (tree / "src" / "deep").mkdir(parents=True)
        (tree / "docs").mkdir()
        (tree / "src" / "main.py").write_text("print('hi')\n" * 40)
        (tree / "src" / "deep" / "util.go").write_text("package deep\n")
        (tree / "README.md").write_text("# tree\n")
        (tree / ".hidden").mkdir()
        return tree

    def test_a_remote_git_repo_browses_like_a_local_one(self) -> None:
        if not shutil.which("git"):
            self.skipTest("git is not installed")
        tree = self.make_tree("git-tree")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@e", "-C", str(tree)]
        subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
        subprocess.run([*git, "add", "src", "README.md"], check=True)
        subprocess.run([*git, "commit", "-qm", "one"], check=True)
        (tree / "docs" / "new.md").write_text("new\n")
        self.assertEqual(
            self.browse(f"fakehost:{tree}", preview=True)["preview"]["repository"][
                "kind"
            ],
            "git",
        )
        self.assert_same_answers(tree)
        self.assert_same_answers(tree / "src")

    def test_a_remote_folder_answers_with_the_hosts_state(self) -> None:
        query = urllib.parse.urlencode({"location": "gone:/srv"})
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.app.api(f"/workspaces?{query}").close()
        self.assertEqual(refused.exception.code, 503)
        body = json.loads(refused.exception.read())
        self.assertEqual(body["status"], 503)
        self.assertIn("Connection refused", body["detail"])
        self.assertEqual(self.host("gone")["state"], "unreachable")
        # A session there still composes, its project files skipped.
        session = self.create("gone:/srv/app")["id"]
        with self.app.api(f"/sessions/{session}/catalog") as response:
            self.assertTrue(json.load(response)["discovery"]["candidates"])
        # A ~ path lists the remote home.
        listed = self.browse("fakehost:~")
        self.assertEqual(listed["directory"], f"fakehost:{self.remote_home}")
        self.assertIn(self.project.name, [entry["name"] for entry in listed["items"]])

    def read_file(self, session: str, path: str) -> dict[str, Any]:
        query = urllib.parse.urlencode({"path": path})
        with self.app.api(f"/sessions/{session}/files?{query}") as response:
            return json.load(response)

    def refused_file(self, session: str, path: str) -> tuple[int, str]:
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.read_file(session, path)
        return refused.exception.code, json.load(refused.exception)["code"]

    def test_files_read_on_the_host_like_local_ones(self) -> None:
        with self.app.api("/server") as response:
            self.assertEqual(json.load(response)["capabilities"]["file_reading"], 1)
        (self.project / "src").mkdir()
        (self.project / "src" / "main.py").write_text("print('hi')\n")
        (self.project / "big.txt").write_bytes(b"x" * (1024 * 1024 + 1))
        (self.project / "blob.bin").write_bytes(b"a\0b")
        (self.project / "latin1.txt").write_bytes(b"caf\xe9")
        local = self.create(str(self.project))["id"]
        remote = self.create(f"fakehost:{self.project}")["id"]
        main = self.project / "src" / "main.py"
        for session, shown in ((local, str(main)), (remote, f"fakehost:{main}")):
            for path in ("src/main.py", "src/../src/main.py", str(main), shown):
                read = self.read_file(session, path)
                self.assertEqual(read["path"], shown)
                self.assertEqual(read["text"], "print('hi')\n")
                self.assertEqual(read["size"], 12)
            self.assertEqual(
                self.refused_file(session, "big.txt"), (413, "file_too_large")
            )
            for path in ("blob.bin", "latin1.txt"):
                self.assertEqual(
                    self.refused_file(session, path), (415, "file_not_text")
                )
            for path in ("missing.txt", "src"):
                self.assertEqual(
                    self.refused_file(session, path), (404, "file_not_found")
                )
            self.assertEqual(
                self.refused_file(session, "other:/etc/hosts"),
                (400, "invalid_request"),
            )
        self.assertEqual(self.refused_file(operation_id(), "src/main.py")[0], 404)

    def test_changes_and_file_listings_come_from_the_host(self) -> None:
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@e"]
        subprocess.run([*git, "init", "-q", "-b", "main"], cwd=self.project, check=True)
        (self.project / "kept.txt").write_text("one\n")
        (self.project / ".gitignore").write_text("*.log\n")
        subprocess.run([*git, "add", "."], cwd=self.project, check=True)
        subprocess.run([*git, "commit", "-qm", "one"], cwd=self.project, check=True)
        (self.project / "kept.txt").write_text("two\n")
        (self.project / "new.txt").write_text("new\n")
        (self.project / "blob.bin").write_bytes(b"\0\1")
        (self.project / "run.log").write_text("ignored\n")
        local = self.create(str(self.project))["id"]
        remote = self.create(f"fakehost:{self.project}")["id"]

        def changes(session: str) -> dict[str, Any]:
            with self.app.api(f"/sessions/{session}/changes") as response:
                return json.load(response)

        here, there = changes(local), changes(remote)
        self.assertEqual(there["checkout"]["root"], f"fakehost:{self.project}")
        there["checkout"]["root"] = here["checkout"]["root"]
        self.assertEqual(there, here)
        self.assertEqual(
            [(f["path"], f["status"]) for f in here["files"]],
            [
                ("blob.bin", "untracked"),
                ("kept.txt", "modified"),
                ("new.txt", "untracked"),
            ],
        )

        remote_items = self.browse(f"fakehost:{self.project}", include="files")["items"]
        local_items = self.browse(self.project, include="files")["items"]
        for row in remote_items:
            row["location"] = row["location"].removeprefix("fakehost:")
        self.assertEqual(remote_items, local_items)
        ignored = {row["name"]: row["ignored"] for row in local_items}
        self.assertEqual((ignored["run.log"], ignored["new.txt"]), (True, False))

    def test_project_instructions_and_skills_come_from_the_host(self) -> None:
        (self.project / "AGENTS.md").write_text("remote rule: always say banana\n")
        skill = self.project / ".agents" / "skills" / "far-skill"
        skill.mkdir(parents=True)
        (skill / "SKILL.md").write_text(
            "---\nname: far-skill\ndescription: a skill that lives on the host\n"
            "---\nbody\n"
        )
        session = self.create(f"fakehost:{self.project}")["id"]
        self.app.prompt(session, "hello").close()
        self.app.idle(session, timeout=60)
        request = json.dumps(self.provider.requests[-1]["request"])
        self.assertIn("always say banana", request)
        self.assertIn("a skill that lives on the host", request)
        self.assertNotIn("aren't available yet", request)


if __name__ == "__main__":
    unittest.main()
