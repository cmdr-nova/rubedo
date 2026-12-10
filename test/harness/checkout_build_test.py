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
import subprocess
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


class Checkout:
    """A scratch checkout with albedo's launchers and a fake `gleam`."""

    def __init__(self, scratch: Path) -> None:
        self.checkout = scratch.resolve() / "checkout"
        launchers = self.checkout / "priv" / "bin"
        launchers.mkdir(parents=True)
        for name in ("albedo-build", "albedo-daemon"):
            (ROOT / "apps" / "albedo" / "priv" / "bin" / name).copy(
                launchers / name, preserve_metadata=True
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
        return subprocess.run(  # noqa: S603
            [str(self.checkout / "priv" / "bin" / name)],
            env={**self.environment, **environment},
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )


def test_the_launcher_starts_the_daemon_without_a_moved_modules_stale_beam(
    tmp_path: Path,
) -> None:
    checkout = Checkout(tmp_path)
    checkout.beam("albedo", "albedo_http")
    result = checkout.run_launcher("albedo-daemon")
    assert result.returncode == 0, result.stderr
    assert (checkout.checkout / "ran").read_text().split() == ["albedo.beam"]
    assert "albedo_http" in result.stderr
    assert checkout.beam("albedo_http", "albedo_http").exists()


def test_a_build_with_no_shared_module_is_left_as_it_is(tmp_path: Path) -> None:
    checkout = Checkout(tmp_path)
    kept = checkout.beam("albedo", "albedo@lifecycle@server")
    result = checkout.run_launcher("albedo-build")
    assert result.returncode == 0, result.stderr
    assert kept.exists()
    # A storage helper's stdout is its JSON answer, so the build stays off it.
    assert result.stdout == ""


def test_a_module_a_rebuild_still_shares_refuses_the_launch(tmp_path: Path) -> None:
    checkout = Checkout(tmp_path)
    checkout.beam("albedo", "albedo_http")
    result = checkout.run_launcher("albedo-daemon", FAKE_STILL_STALE="1")
    assert result.returncode != 0
    assert "still holds albedo_http" in result.stderr
    assert not (checkout.checkout / "ran").exists()
