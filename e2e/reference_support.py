"""The reference build that mixed-version scenarios run beside this checkout.

test/reference-daemon.sh pins, builds, and caches it; robot-docs/testing.md
("Mixed-version moves") says when to bump the pin.
"""

import functools
import os
import subprocess
from pathlib import Path
from typing import Any

from harness import ROOT


@functools.cache
def reference() -> Path:
    """The reference build's directory, built on first use."""
    built = subprocess.run(  # noqa: S603
        [str(ROOT / "test/reference-daemon.sh")],
        text=True,
        capture_output=True,
        check=False,
    )
    if built.returncode:
        raise RuntimeError("building the reference daemon failed:\n" + built.stderr)
    return Path(built.stdout.strip().splitlines()[-1])


def run_reference(daemon: Any) -> None:
    """Point `daemon`'s environment at the reference daemon and its CLI, so
    its next boot runs the older build on the same home. Its kernels run on
    this checkout's interpreter: a cached build names the one it was built
    with, which a kernel dependency change replaces."""
    build = reference()
    daemon.env["ALBEDO_DAEMON"] = str(build / "daemon" / "albedo-daemon")
    daemon.env["ALBEDO_TEST_CLI"] = str(build / "albedo")
    daemon.env["ALBEDO_ROOT"] = str(build / "src")
    if "ALBEDO_KERNEL_PYTHON" in os.environ:
        daemon.env["ALBEDO_KERNEL_PYTHON"] = os.environ["ALBEDO_KERNEL_PYTHON"]


def run_current(daemon: Any) -> None:
    """Undo `run_reference`: `daemon`'s next boot runs this checkout again."""
    for key in (
        "ALBEDO_DAEMON",
        "ALBEDO_TEST_CLI",
        "ALBEDO_ROOT",
        "ALBEDO_KERNEL_PYTHON",
    ):
        if key in daemon.pristine_env:
            daemon.env[key] = daemon.pristine_env[key]
        else:
            daemon.env.pop(key, None)
