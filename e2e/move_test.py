"""Moving a session to another daemon, driven by the source daemon.

The source's PATH holds a loopback ssh that runs each command locally with
the "remote" host's ALBEDO_HOME set to the peer daemon's home (or to a fake
older daemon's), so the relay the move stages and runs over ssh reads that
daemon's daemon.json and calls it, as it would on vassago. Its login shell
reads no profile, so the PATH the ssh sets is the host's. A host named `gone`
cannot be reached. A test that creates the `stall` switch holds the relay at the
first segment it forwards, so the source daemon can be stopped mid-copy.

Only the assembled daemons show the move's ssh transport and the driver going on
after a restart. Preflight's answers (protocol, schema, profiles) are checked
in process by apps/albedo/test/albedo/transfer/move_preflight_test.gleam, and
staging, activation and finish by the other tests beside it.
"""

import json
import os
import shlex
import shutil
import tempfile
import unittest
import urllib.error
from pathlib import Path
from typing import Any

from _transfer_support import (
    executable,
    login_shell,
    preflight,
    read_move,
    remote_bin,
    settled_move,
    start_move,
    wait_for,
)
from harness import (
    ROOT,
    Albedo,
    Provider,
    exclusive_class,
    operation_id,
    peer_daemon,
    text,
)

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
[ -n "$query" ] && exit 0
if [ "$target" = gone ]; then
  echo "ssh: connect to host gone port 22: Connection refused" >&2
  exit 255
fi
daemon_home=$(cat {hosts}/"$target")
run=
case "$*" in
  *albedo_transfer_relay*)
    [ -e {stall} ] && run="python3 {hold}"
    ;;
esac
path={path}
exec env -i HOME={home} ALBEDO_HOME="$daemon_home" \
PATH="$path" SHELL={login} $run /bin/sh -c "$*"
"""

# Runs the relay command, passing its frames through until the first segment
# chunk, where it says so and holds until released (or a minute passes).
HOLD = """
import os, subprocess, sys, time
child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE)
source, frames = sys.stdin.buffer, 0
while True:
    header = source.read(4)
    if len(header) < 4:
        break
    payload = source.read(int.from_bytes(header, "big"))
    if frames % 2 == 0 and b"/import/segments/" in payload:
        open({stalled!r}, "w").close()
        deadline = time.monotonic() + 60
        while not os.path.exists({release!r}) and time.monotonic() < deadline:
            time.sleep(0.1)
    frames += 1
    child.stdin.write(header + payload)
    child.stdin.flush()
child.stdin.close()
sys.exit(child.wait())
"""


# exclusive: sets the daemon's PATH for the loopback ssh, and one test
# restarts the source daemon
@exclusive_class
class MoveTests(unittest.TestCase):
    remote_home: Path
    hosts: Path
    ssh_log: Path
    stall: Path
    stalled: Path
    release: Path

    def setUp(self) -> None:
        def prepare(app: Albedo) -> None:
            # The switches and logs are this test's; the ssh on the daemon's
            # PATH, and the host's home the daemon remembers, stay put for the
            # class's tests and are rewritten to point here.
            root = Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            self.remote_home = app.root / "remote-home"
            self.hosts = root / "hosts"
            self.ssh_log = root / "ssh.log"
            self.stall = root / "stall"
            self.stalled = root / "stalled"
            self.release = root / "release"
            self.hosts.mkdir()
            local = app.root / "local-bin"
            for directory in (self.remote_home, local):
                directory.mkdir(exist_ok=True)
            remote = remote_bin(root / "remote-bin")
            hold = root / "hold.py"
            hold.write_text(
                HOLD.format(stalled=str(self.stalled), release=str(self.release))
            )
            login = login_shell(local)
            path = app.daemon.env["PATH"]
            executable(
                local / "ssh",
                FAKE_SSH.format(
                    log=self.ssh_log,
                    hosts=self.hosts,
                    stall=self.stall,
                    hold=hold,
                    home=self.remote_home,
                    path=shlex.quote(f"{remote}{os.pathsep}{path}"),
                    login=login,
                ),
            )
            app.daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
            app.daemon.env["PATH"] = f"{local}{os.pathsep}{path}"

        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(lambda: self.release.touch())
        # The target runs the source's profiles unless a test says otherwise.
        self.target = peer_daemon(
            "move-target",
            prepare=lambda peer: shutil.copy(
                self.app.home / "config.json", peer.home / "config.json"
            ),
        )
        (self.hosts / "vassago").write_text(str(self.target.home))
        self.destination = Path(tempfile.mkdtemp(prefix="dest-", dir=self.remote_home))

    def session(self) -> str:
        session = self.app.session()
        self.app.prompt(session, "hello").close()
        self.app.idle(session)
        return session

    def preflight(self, session: str, target: str) -> dict[str, Any]:
        return preflight(self.app, session, target)

    def move(self, session: str, transfer: str, target: str) -> dict[str, Any]:
        return start_move(self.app, session, transfer, target)

    def read(self, transfer: str) -> dict[str, Any]:
        return read_move(self.app, transfer)

    def settled(self, transfer: str, timeout: float = 90) -> dict[str, Any]:
        return settled_move(self.app, transfer, timeout)

    def test_a_session_moves_and_the_source_copy_refuses_input(self) -> None:
        session = self.session()
        target = f"vassago:{self.destination}"
        found = self.preflight(session, target)
        self.assertTrue(found["available"], found)
        self.assertIsNone(found["reason"])
        self.assertEqual(found["sessions"], [session])
        self.assertEqual(found["target_daemon"]["host"], "vassago")
        self.assertEqual(found["target_daemon"]["home"], str(self.target.home))
        self.assertIsInstance(found["target_daemon"]["protocol"], int)

        transfer = operation_id()
        started = self.move(session, transfer, target)
        self.assertEqual(started["session_id"], session)
        self.assertEqual(started["target"], target)
        # A repeat answers the same move.
        self.assertEqual(self.move(session, transfer, target)["id"], transfer)

        waiting = self.settled(transfer)
        self.assertEqual(waiting["state"], "checklist", waiting)
        self.assertEqual(waiting["bindings"], [])
        with self.app.api(f"/transfers/{transfer}/finish", {}) as response:
            moved = json.load(response)
        self.assertEqual(moved["state"], "active", moved)
        self.assertIsNone(moved["error"])
        self.assertEqual(moved["target_session_id"], session)
        self.assertEqual(moved["target_home"], str(self.target.home))
        progress = moved["progress"]
        self.assertGreater(progress["bytes_total"], 0)
        self.assertEqual(progress["bytes_done"], progress["bytes_total"])

        with self.app.api(f"/sessions/{session}?tail=0") as response:
            record = json.load(response)["moved"]
        self.assertEqual(record["host"], "vassago")
        self.assertEqual(record["workspace"], target)
        self.assertEqual(record["transfer_id"], transfer)
        with self.app.api("/sessions") as response:
            [listed] = [s for s in json.load(response)["items"] if s["id"] == session]
        self.assertEqual(listed["moved"], record)

        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.app.prompt(session, "still here?")
        self.assertEqual(refused.exception.code, 409)
        problem = json.load(refused.exception)
        self.assertEqual(problem["code"], "session_moved")
        self.assertIn("vassago", problem["detail"])

        with self.target.api(f"/sessions/{session}?tail=0") as response:
            arrived = json.load(response)
        self.assertEqual(arrived["workspace"], str(self.destination))
        self.assertIsNone(arrived["moved"])
        # The target's token stays on the target: never in an ssh command line.
        self.assertNotIn(self.target.connection["token"], self.ssh_log.read_text())

    def test_a_move_resumes_its_copy_after_the_source_daemon_restarts(self) -> None:
        session = self.session()
        target = f"vassago:{self.destination}"
        self.stall.touch()
        transfer = operation_id()
        self.move(session, transfer, target)
        wait_for(self.stalled.exists, message="the relay never forwarded a segment")
        self.assertEqual(self.read(transfer)["state"], "copying")
        self.stall.unlink()
        self.app.restart(crash=True)
        # The restarted daemon reads the ledger, not a client, and goes on.
        self.assertIn(
            self.read(transfer)["state"], ("copying", "activating", "checklist")
        )
        moved = self.settled(transfer)
        self.assertEqual(moved["state"], "checklist", moved)
        relays = [
            line
            for line in self.ssh_log.read_text().splitlines()
            if "albedo_transfer_relay" in line
        ]
        self.assertGreaterEqual(len(relays), 2)
        with self.target.api(f"/sessions/{session}?tail=0") as response:
            self.assertEqual(json.load(response)["id"], session)


if __name__ == "__main__":
    unittest.main()
