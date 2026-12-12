"""Make the Nix wrapper available to jobs with a Nix installation."""

import sys
from pathlib import Path

from albedo_api import PythonApi
from albedo_plugins import run
from albedo_plugins.run_shims import Shim

NIX = r"""#!/bin/sh
# albedo's nix: albedo_nix.py with the kernel's Python, else the next nix on PATH.
here=$(cd "$(dirname "$0")" && pwd)
if [ -z "${ALBEDO_PLAIN_NIX:-}" ] && [ -x "${ALBEDO_SHIMS_PYTHON:-}" ]; then
  exec "$ALBEDO_SHIMS_PYTHON" -E -s "$ALBEDO_SHIMS_LIB/albedo_nix.py" "$here" "$@"
fi
PATH=$(printf %s "$PATH" | tr : '\n' | grep -vxF "$here" | paste -sd: -)
exec nix "$@"
"""


def setup(_api: PythonApi) -> dict[str, object]:
    run.register_shim(
        Shim(
            needs="nix",
            name="nix",
            script=NIX,
            fallbacks=("/nix/var/nix/profiles/default/bin", "~/.nix-profile/bin"),
            env=(
                ("ALBEDO_SHIMS_PYTHON", sys.executable),
                ("ALBEDO_SHIMS_LIB", str(Path(__file__).resolve().parent)),
            ),
        )
    )
    return {}
