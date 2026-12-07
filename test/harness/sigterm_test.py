"""SIGTERM requests one drain and still exits when process slots run out.

A disposable VM exposes callback counts hidden by the daemon registry's own
shutdown guard. Exhausting that VM also tests both watchdog allocations without
exhausting the test runner or relying on daemon timing.
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

EXHAUST = """
Fill = fun F() ->
    try spawn(fun() -> receive stop -> ok end end) of
        _ -> F()
    catch error:system_limit -> ok end
end,
Fill()
"""


class SigtermTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.directory = tempfile.TemporaryDirectory(prefix="albedo-sigterm-test-")
        cls.addClassCleanup(cls.directory.cleanup)
        root = Path(cls.directory.name)
        # A failed watchdog allocation must not enter potentially blocking cleanup.
        cleanup = root / "albedo_code.erl"
        cleanup.write_text(
            "-module(albedo_code).\n-export([cleanup/0]).\n"
            "cleanup() -> receive stop -> ok end.\n"
        )
        subprocess.run(
            [
                "erlc",
                "-Wall",
                "-o",
                str(root),
                str(ROOT / "apps/albedo/src/albedo/lifecycle/albedo_sigterm.erl"),
                str(cleanup),
            ],
            check=True,
            capture_output=True,
            text=True,
        )

    def run_vm(self, expression: str) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(
            [
                "erl",
                "+S",
                "2:2",
                "+P",
                "1024",
                "-noshell",
                "-pa",
                self.directory.name,
                "-eval",
                expression,
            ],
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_acknowledged_signals_request_the_drain_only_once(self) -> None:
        result = self.run_vm(
            """
Owner = self(),
{ok, nil} = albedo_sigterm:install(fun() -> Owner ! requested end, 1),
ok = gen_event:sync_notify(erl_signal_server, sigterm),
ok = gen_event:sync_notify(erl_signal_server, sigterm),
receive requested -> ok after 1000 -> error(no_request) end,
receive requested -> error(duplicate_request) after 0 -> ok end,
io:format("one request~n"),
erlang:halt(0).
"""
        )
        self.assertIn("one request", result.stdout)

    def test_exhaustion_before_the_signal_does_not_block_in_cleanup(self) -> None:
        self.run_vm(
            "{ok, nil} = albedo_sigterm:install(fun() -> ok end, 1),"
            + EXHAUST
            + ", ok = gen_event:sync_notify(erl_signal_server, sigterm),"
            "error(signal_did_not_stop_vm)."
        )

    def test_exhaustion_after_the_signal_does_not_disable_the_final_halt(self) -> None:
        self.run_vm(
            "{ok, nil} = albedo_sigterm:install(fun() -> ok end, 1),"
            "ok = gen_event:sync_notify(erl_signal_server, sigterm),"
            + EXHAUST
            + ", receive after infinity -> ok end."
        )


if __name__ == "__main__":
    unittest.main()
