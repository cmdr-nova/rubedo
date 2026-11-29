"""The package hook restarts only web gateway units that run this package.

It runs as root on every install and upgrade, for every user manager. A unit
whose loaded definition starts another program (a Home Manager unit on its
own Nix store path, a unit from another installation) must not be
restarted, nor a stopped unit, and no failure may fail the transaction. Fake
systemctl and busctl commands stand in for the user managers, so the hook's own
unit filter is what decides. The fake systemctl show prints ExecStart as the
real one does, unquoted, so a hook that read it would misread a quoted path.
"""

import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest

HOOK = Path(__file__).resolve().parents[2] / "release" / "packages" / "restart-web.sh"

PACKAGED = "/usr/lib/albedo/bin/albedo"


Command = tuple[str, list[str]]
Unit = tuple[str, str, list[Command] | None]


def command(path: str, *args: str) -> Command:
    """One ExecStart command as systemd holds it: the path and the argv."""
    return (path, [path, *args])


# Each unit: whether it is active, and the commands its loaded definition
# starts, as busctl reports the ExecStart property. None is a unit whose
# property cannot be read.
UNITS: dict[str, list[Unit]] = {
    "1000": [
        (
            "systems.albedo.web-native.service",
            "active",
            [command(PACKAGED, "web", "--service")],
        ),
        (
            "albedo-web.service",
            "active",
            [command("/nix/store/abc-albedo/bin/albedo-web", "--service")],
        ),
        (
            "systems.albedo.web-stopped.service",
            "inactive",
            [command(PACKAGED, "web", "--service")],
        ),
        (
            "systems.albedo.web-other.service",
            "active",
            [command("/opt/other/bin/albedo", "web", "--service")],
        ),
        ("systems.albedo.web-unknown.service", "active", None),
        # systemctl show prints this path unquoted, as "/usr/bin/albedo".
        (
            "systems.albedo.web-quoted.service",
            "active",
            [command("/usr/bin/albedo ; local", "web", "--service")],
        ),
        (
            "systems.albedo.web-two.service",
            "active",
            [command(PACKAGED, "web"), command(PACKAGED, "web")],
        ),
    ],
    "1001": [
        (
            "albedo-web.service",
            "active",
            [command("/usr/bin/albedo-web", "--service")],
        ),
    ],
}

# A manager that fails every call must not fail the hook.
FAILING = "1002"

# A manager reached only through its private socket has no bus for busctl,
# so its units are skipped.
PRIVATE_ONLY: dict[str, list[Unit]] = {
    "1004": [
        (
            "albedo-web.service",
            "active",
            [command("/usr/bin/albedo-web", "--service")],
        ),
    ],
}


def object_name(unit: str) -> str:
    return "".join(c if c.isalnum() else "_" for c in unit)


def shown(commands: list[Command] | None) -> str:
    """ExecStart as systemctl show prints it: unquoted text."""
    return " ".join(
        "{ path=%s ; argv[]=%s ; ignore_errors=no ; }" % (path, " ".join(argv))
        for path, argv in commands or []
    )


SYSTEMCTL = r"""#!/bin/sh
[ -f "$XDG_RUNTIME_DIR/fail" ] && exit 1
shift # --user
case $1 in
list-units)
  case "$*" in *--state=active*) only=active ;; *) only= ;; esac
  while read -r unit state; do
    if [ -z "$only" ] || [ "$state" = "$only" ]; then echo "$unit loaded $state running albedo web"; fi
  done <"$XDG_RUNTIME_DIR/units" ;;
show)
  unit=$(eval echo "\${$#}")
  cat "$XDG_RUNTIME_DIR/shown/$unit" ;;
try-restart)
  unit=$(eval echo "\${$#}")
  echo "$(basename "$XDG_RUNTIME_DIR") $unit" >>"$RESTARTS" ;;
esac
exit 0
"""

# busctl --user --json=short call ... GetUnit s UNIT, and
# busctl --user --json=short get-property ... OBJECT ... ExecStart.
BUSCTL = r"""#!/bin/sh
[ -f "$XDG_RUNTIME_DIR/fail" ] && exit 1
[ "$DBUS_SESSION_BUS_ADDRESS" = "unix:path=$XDG_RUNTIME_DIR/bus" ] || exit 1
case $3 in
call)
  unit=$(eval echo "\${$#}")
  name=$(printf '%s' "$unit" | tr -c 'A-Za-z0-9' _)
  echo '{"type":"o","data":["/org/freedesktop/systemd1/unit/'"$name"'"]}' ;;
get-property)
  object=$5
  file="$XDG_RUNTIME_DIR/exec/${object##*/}"
  [ -f "$file" ] || exit 1
  cat "$file" ;;
esac
exit 0
"""

RUNUSER = r"""#!/bin/sh
while [ "$1" != -- ]; do shift; done
shift
exec "$@"
"""

ID = r"""#!/bin/sh
echo "user$2"
"""


class RestartWebTest(unittest.TestCase):
    def test_only_active_units_of_this_package_restart(self) -> None:
        with tempfile.TemporaryDirectory(prefix="restart-web-") as directory:
            root = Path(directory)
            tools = root / "bin"
            tools.mkdir()
            for name, script in (
                ("systemctl", SYSTEMCTL),
                ("busctl", BUSCTL),
                ("runuser", RUNUSER),
                ("id", ID),
            ):
                path = tools / name
                path.write_text(script)
                path.chmod(0o755)
            runtimes = root / "run"
            sockets = []

            def listen(path: Path) -> None:
                path.parent.mkdir(parents=True, exist_ok=True)
                listener = socket.socket(socket.AF_UNIX)
                listener.bind(str(path))
                sockets.append(listener)

            listen(runtimes / FAILING / "bus")
            (runtimes / FAILING / "fail").touch()
            for managers, bus in ((UNITS, True), (PRIVATE_ONLY, False)):
                for uid, units in managers.items():
                    runtime = runtimes / uid
                    listen(runtime / "systemd" / "private")
                    if bus:
                        listen(runtime / "bus")
                    (runtime / "units").write_text(
                        "".join(f"{unit} {state}\n" for unit, state, _ in units)
                    )
                    for directory in ("exec", "shown"):
                        (runtime / directory).mkdir()
                    for unit, _, commands in units:
                        (runtime / "shown" / unit).write_text(shown(commands) + "\n")
                        if commands is None:
                            continue
                        (runtime / "exec" / object_name(unit)).write_text(
                            json.dumps(
                                {
                                    "type": "a(sasbttttuii)",
                                    "data": [
                                        [path, argv, False, 0, 0, 0, 0, 0, 0, 0]
                                        for path, argv in commands
                                    ],
                                },
                                separators=(",", ":"),
                            )
                            + "\n"
                        )
            # A runtime directory without a manager is skipped.
            (runtimes / "1003").mkdir()
            restarts = root / "restarts"
            try:
                result = subprocess.run(
                    ["sh", str(HOOK)],
                    env={
                        "PATH": f"{tools}:{os.environ['PATH']}",
                        "ALBEDO_USER_RUNTIME_ROOT": str(runtimes),
                        "RESTARTS": str(restarts),
                    },
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
            finally:
                for listener in sockets:
                    listener.close()
            self.assertEqual(result.returncode, 0, result.stderr)
            restarted = (
                sorted(restarts.read_text().splitlines()) if restarts.exists() else []
            )
            self.assertEqual(
                restarted,
                ["1000 systems.albedo.web-native.service", "1001 albedo-web.service"],
            )


if __name__ == "__main__":
    unittest.main()
