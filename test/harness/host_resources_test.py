"""Host resources in a VM that installed none, as a sealing or helper VM is.

Every entry point that reads albedo's shipped files or starts its Python
helpers installs the host resources first (robot-docs/runtime.md, "Host
resources"). A VM that skipped it must get typed errors rather than a crash,
and the sealing VM, which installs nothing, must build the same extension
declarations a daemon does. Neither shows in a daemon scenario: every daemon
installs before it does anything else.
"""

import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


def ebins() -> list[str]:
    # The gate's sealed snapshot when there is one: `gleam test` may be
    # rebuilding build/dev while this runs.
    snapshot = os.environ.get("ALBEDO_TEST_DAEMON")
    root = Path(snapshot).parent if snapshot else ROOT / "build/dev/erlang"
    found = sorted(str(path) for path in root.glob("*/ebin"))
    if not found:
        raise RuntimeError(f"no compiled applications under {root}")
    return found


def fresh_vm(expression: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["erl", "+S", "2:2", "-noshell", "-pa", *ebins(), "-eval", expression],
        capture_output=True,
        text=True,
        timeout=120,
    )


class HostResourcesTest(unittest.TestCase):
    def run_vm(self, expression: str) -> None:
        result = fresh_vm(expression + ' io:put_chars(<<"ok">>), halt().')
        self.assertEqual(
            (result.returncode, result.stdout[-2:]),
            (0, "ok"),
            result.stdout + result.stderr,
        )

    def test_a_vm_without_an_install_gets_typed_errors(self):
        self.run_vm(
            "none = 'albedo@harness@sdk@host_resources':assets(),"
            " {error, nil} = 'albedo@harness@sdk@priv':directory(),"
            " none = 'albedo@harness@sdk@priv':shipped(<<\"skills\">>),"
            # No roots, so a TLS client fails its certificate check rather
            # than trusting roots albedo's policy would leave out.
            " [] = 'albedo@harness@sdk@host_resources':trusted_roots(),"
            ' Script = {python_script, <<"albedo_discord.py">>, <<"probe">>, [], []},'
            " {error, not_installed} ="
            "   'albedo@harness@sdk@host_resources':open_python(Script),"
            " {error, not_installed} ="
            "   'albedo@harness@sdk@host_resources':open_kernel_script(Script),"
            ' {start_failed, <<"albedo\'s host resources are not installed">>} ='
            "   'albedo@harness@sdk@helper':run(<<\"albedo_hook_command.py\">>,"
            '     <<"probe">>, <<"{}">>, 1000),'
        )

    def test_sealed_declarations_do_not_depend_on_an_install(self):
        # What build_identity.seal_build caches, built before and after an
        # install in one VM, as the sealing VM and the daemon would.
        self.run_vm(
            "{ok, _} = application:ensure_all_started(crypto),"
            " Before = 'albedo@harness@extensions':declared(),"
            " nil = 'albedo@harness@host_install':install(),"
            " After = 'albedo@harness@extensions':declared(),"
            " true = Before =:= After,"
            " {some, Assets} = 'albedo@harness@sdk@host_resources':assets(),"
            " {ok, Assets} = 'albedo@harness@sdk@priv':directory(),"
            " true = filelib:is_dir(Assets),"
        )


if __name__ == "__main__":
    unittest.main()
