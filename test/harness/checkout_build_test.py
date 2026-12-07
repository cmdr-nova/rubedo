"""A daemon launched from a checkout must not load a module's stale beam.

Gleam keeps the beam of a module deleted from albedo's src/. When the HTTP
client moved into the `albedo_http` package with its name kept, a checkout that
had built the old module started a daemon that loaded the old `albedo_http`,
and every session crashed on `undefined function albedo_http:options/0` while
its clients showed it preparing. The end-to-end suites share one build
directory, so none of them can plant a stale beam in it. These tests run the
real launcher and build step in a scratch checkout against a `gleam` that keeps
stale beams as Gleam does."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# `gleam build` builds albedo's application only when it is missing, as an
# incremental build leaves a stale beam alone. `gleam run` records the beams
# albedo's application holds when the daemon would start.
GLEAM = """#!/bin/sh
app="$PWD/build/dev/erlang/albedo"
case $1 in
build)
    echo "building"
    if [ ! -d "$app/ebin" ]; then
        mkdir -p "$app/ebin"
        : >"$app/ebin/albedo.beam"
        if [ -n "${FAKE_STILL_STALE:-}" ]; then
            : >"$app/ebin/albedo_http.beam"
        fi
    fi
    ;;
run) ls "$app/ebin" >"$PWD/ran" ;;
esac
"""


class CheckoutBuildTest(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.checkout = Path(scratch.name).resolve() / "checkout"
        launchers = self.checkout / "priv" / "bin"
        launchers.mkdir(parents=True)
        for name in ("albedo-build", "albedo-daemon"):
            shutil.copy2(
                ROOT / "apps" / "albedo" / "priv" / "bin" / name, launchers / name
            )
        tools = self.checkout.parent / "tools"
        tools.mkdir()
        (tools / "gleam").write_text(GLEAM)
        (tools / "gleam").chmod(0o755)
        self.environment = {
            **os.environ,
            "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
        }
        self.app = self.checkout / "build" / "dev" / "erlang" / "albedo" / "ebin"
        self.beam("albedo", "albedo")
        self.beam("albedo_http", "albedo_http")

    def beam(self, application: str, module: str) -> Path:
        ebin = self.checkout / "build" / "dev" / "erlang" / application / "ebin"
        ebin.mkdir(parents=True, exist_ok=True)
        beam = ebin / f"{module}.beam"
        beam.touch()
        return beam

    def run_launcher(
        self, name: str, **environment: str
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self.checkout / "priv" / "bin" / name)],
            env={**self.environment, **environment},
            capture_output=True,
            text=True,
            timeout=60,
        )

    def test_the_launcher_starts_the_daemon_without_a_moved_modules_stale_beam(
        self,
    ) -> None:
        self.beam("albedo", "albedo_http")
        result = self.run_launcher("albedo-daemon")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.checkout / "ran").read_text().split(), ["albedo.beam"])
        self.assertIn("albedo_http", result.stderr)
        self.assertTrue(self.beam("albedo_http", "albedo_http").exists())

    def test_a_build_with_no_shared_module_is_left_as_it_is(self) -> None:
        kept = self.beam("albedo", "albedo@lifecycle@server")
        result = self.run_launcher("albedo-build")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(kept.exists())
        # A storage helper's stdout is its JSON answer, so the build stays off it.
        self.assertEqual(result.stdout, "")

    def test_a_module_a_rebuild_still_shares_refuses_the_launch(self) -> None:
        self.beam("albedo", "albedo_http")
        result = self.run_launcher("albedo-daemon", FAKE_STILL_STALE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still holds albedo_http", result.stderr)
        self.assertFalse((self.checkout / "ran").exists())


if __name__ == "__main__":
    unittest.main()
