"""Native desktop GUI automation through cua-driver.

The plugin speaks MCP JSON-RPC 2.0 over a persistent `cua-driver mcp` stdio
subprocess per kernel session, so snapshot element tokens and session state stay
alive across cells and are reaped automatically when the kernel exits or calls
`await cua.close()`. Cua Spaces, over cua-spacesd rather than the driver, live in
`cua_spaces` and appear as `cua.spaces`.
"""

# Cache top-level modules before the kernel replaces its startup sys.path entry;
# cua_spaces loads on first use afterwards.
import albedo_ws as albedo_ws
from albedo_plugins.cua.api import (
    Cua as Cua,
)
from albedo_plugins.cua.api import (
    Window as Window,
)
from albedo_plugins.cua.api import (
    cua as cua,
)
from albedo_plugins.cua.api import (
    setup as setup,
)
from albedo_plugins.cua.driver import _settings as _settings
from albedo_plugins.cua.driver import configured as configured
from albedo_plugins.cua.observation import (
    Observation as Observation,
)
from albedo_plugins.cua.observation import (
    find as find,
)
from albedo_plugins.cua.observation import (
    one as one,
)
from albedo_plugins.cua.observation import (
    render as render,
)
from albedo_plugins.cua_context import STATE as _STATE
from albedo_plugins.cua_context import CuaError as CuaError

__all__ = [
    "_STATE",
    "Cua",
    "CuaError",
    "Observation",
    "Window",
    "_settings",
    "configured",
    "cua",
    "find",
    "one",
    "render",
    "setup",
]
