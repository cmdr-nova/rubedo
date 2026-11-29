"""The package hook restarts only web gateway units that run this package.

It runs as root on every install and upgrade, for every user manager. A unit
whose loaded definition starts another program (a Home Manager unit on its
own Nix store path, a unit from another installation) must not be
restarted, nor a stopped unit, and no failure may fail the transaction. A fake
systemctl stands in for the user managers, so the hook's own unit filter is
what decides.
"""

import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest

HOOK = Path(__file__).resolve().parents[2] / "release" / "packages" / "restart-web.sh"

# Each unit: whether it is active, and the program its loaded definition
# starts. A fixture line is "<unit> <active|inactive> <ExecStart value>".
UNITS = {
    "1000": [
        (
            "systems.albedo.web-native.service",
            "active",
            "{ path=/usr/lib/albedo/bin/albedo ; argv[]=/usr/lib/albedo/bin/albedo web --service ; }",
        ),
        (
            "albedo-web.service",
            "active",
            "{ path=/nix/store/abc-albedo/bin/albedo-web ; argv[]=/nix/store/abc-albedo/bin/albedo-web --service ; }",
        ),
        (
            "systems.albedo.web-stopped.service",
            "inactive",
            "{ path=/usr/lib/albedo/bin/albedo ; argv[]=/usr/lib/albedo/bin/albedo web --service ; }",
        ),
        (
            "systems.albedo.web-other.service",
            "active",
            "{ path=/opt/other/bin/albedo ; argv[]=/opt/other/bin/albedo web --service ; }",
        ),
        ("systems.albedo.web-unknown.service", "active", ""),
    ],
    "1001": [
        (
            "albedo-web.service",
            "active",
            "{ path=/usr/bin/albedo-web ; argv[]=/usr/bin/albedo-web --service ; }",
        ),
    ],
    # A manager that fails every call must not fail the hook.
    "1002": "fail",
}

SYSTEMCTL = r"""#!/bin/sh
fixture="$XDG_RUNTIME_DIR/units"
[ -f "$XDG_RUNTIME_DIR/fail" ] && exit 1
shift # --user
case $1 in
list-units)
  case "$*" in *--state=active*) only=active ;; *) only= ;; esac
  while read -r unit state _; do
    if [ -z "$only" ] || [ "$state" = "$only" ]; then echo "$unit loaded $state running albedo web"; fi
  done <"$fixture" ;;
show)
  unit=$(eval echo "\${$#}")
  while read -r name _ starts; do
    [ "$name" = "$unit" ] && echo "$starts"
  done <"$fixture" ;;
try-restart)
  unit=$(eval echo "\${$#}")
  echo "$(basename "$XDG_RUNTIME_DIR") $unit" >>"$RESTARTS" ;;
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
                ("runuser", RUNUSER),
                ("id", ID),
            ):
                path = tools / name
                path.write_text(script)
                path.chmod(0o755)
            runtimes = root / "run"
            sockets = []
            for uid, units in UNITS.items():
                runtime = runtimes / uid
                (runtime / "systemd").mkdir(parents=True)
                listener = socket.socket(socket.AF_UNIX)
                listener.bind(str(runtime / "systemd" / "private"))
                sockets.append(listener)
                if units == "fail":
                    (runtime / "fail").touch()
                    continue
                (runtime / "units").write_text(
                    "".join(
                        f"{unit} {state} {starts}\n" for unit, state, starts in units
                    )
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
