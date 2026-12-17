"""Route Cargo through mbx when it is on a job's PATH.

Clear SDKROOT for mbx because xcrun --sdk expects a name, not a Nix SDK path.
Inside a Nix shell, put the compiler wrapper fingerprint into mbx's cache key
and let mbx wrap the default C and C++ compilers. Keep custom compilers.
"""

from albedo_api import PythonApi
from albedo_plugins import run
from albedo_plugins.run_shims import Shim

CARGO = r"""#!/bin/sh
# albedo's cargo: mbx when it is installed, else the next
# cargo on PATH.
here=$(cd "$(dirname "$0")" && pwd)
# whether compiler $1 is the $2 on PATH, which a build script runs without it
default() {
  a=$(command -v "$1" 2>/dev/null) && b=$(command -v "$2" 2>/dev/null) || return 1
  a=$(realpath "$a" 2>/dev/null) && b=$(realpath "$b" 2>/dev/null) || return 1
  [ "$a" = "$b" ]
}
if [ -z "${ALBEDO_NO_MBX:-}" ] && mbx=$(command -v mbx); then
  if [ -n "${ALBEDO_NIX_ENV:-}" ]; then
    HOST_CFLAGS="${HOST_CFLAGS:-${CFLAGS:-}} -DALBEDO_NIX_ENV_$ALBEDO_NIX_ENV"
    HOST_CXXFLAGS="${HOST_CXXFLAGS:-${CXXFLAGS:-}} -DALBEDO_NIX_ENV_$ALBEDO_NIX_ENV"
    export HOST_CFLAGS HOST_CXXFLAGS
    if default "${CC:-}" cc; then unset CC; fi
    if default "${CXX:-}" c++; then unset CXX; fi
  fi
  MBX_CARGO_SHIM_MODE=1 MBX_CARGO_SHIM_PATH="$0" exec env -u SDKROOT "$mbx" "$@"
fi
PATH=$(printf %s "$PATH" | tr : '\n' | grep -vxF "$here" | paste -sd: -)
exec cargo "$@"
"""


def setup(_api: PythonApi) -> dict[str, object]:
    run.register_shim(Shim(needs="mbx", name="cargo", script=CARGO))
    return {}
