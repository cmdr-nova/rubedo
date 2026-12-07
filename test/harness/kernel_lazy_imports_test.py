"""Catch a lazily loaded plugin module that needs a top-level module the kernel
never loaded.

The kernel imports its plugins with its own directory first on sys.path, then
replaces that entry with the workspace (`albedo_cells.main`). A plugin package
that loads its submodules on first use, such as `albedo_plugins.browser`, runs
those imports afterwards, so a top-level `albedo_*` module they import must
already be in sys.modules. Only the cells that drive the browser notice
otherwise.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PYTHON = ROOT / "python"

# Boot as a spare does, with every plugin module a session might load, leave
# sys.path as albedo_cells.main does, then import every submodule of each
# plugin package that booted.
PROBE = """
import importlib
import pkgutil
import sys

sys.path.insert(0, sys.argv[1])
import albedo_plugins
import albedo_spare

albedo_spare.preimport(
    [info.name for info in pkgutil.iter_modules(albedo_plugins.__path__)]
)
sys.path[0] = ""
packages = [
    module
    for name, module in list(sys.modules.items())
    if name.startswith("albedo_plugins.") and hasattr(module, "__path__")
]
failures = []
for package in packages:
    for info in pkgutil.iter_modules(package.__path__, package.__name__ + "."):
        path = list(sys.path)
        try:
            importlib.import_module(info.name)
        except ImportError as error:
            failures.append(f"{info.name}: {error}")
        finally:
            sys.path[:] = path
print("\\n".join(failures))
"""


class KernelLazyImportTests(unittest.TestCase):
    def test_lazy_plugin_modules_import_after_the_workspace_enters_sys_path(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as workspace:
            result = subprocess.run(
                [sys.executable, "-c", PROBE, str(PYTHON)],
                cwd=workspace,
                capture_output=True,
                text=True,
                timeout=120,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "", result.stdout)


if __name__ == "__main__":
    unittest.main()
