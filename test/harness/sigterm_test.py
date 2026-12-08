"""SIGTERM requests one drain and still exits when process slots run out.

A disposable VM exposes callback counts hidden by the daemon registry's own
shutdown guard. Exhausting that VM also tests both watchdog allocations without
exhausting the test runner or relying on daemon timing.
"""

import functools
import subprocess
import tempfile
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


# Removed when the interpreter exits.
_DIRECTORY = tempfile.TemporaryDirectory(prefix="albedo-sigterm-test-")


@functools.cache
def compiled() -> str:
    """The directory holding the compiled module, built once per process."""
    root = Path(_DIRECTORY.name)
    # A failed watchdog allocation must not enter potentially blocking cleanup.
    cleanup = root / "albedo_code.erl"
    cleanup.write_text(
        "-module(albedo_code).\n-export([cleanup/0]).\n"
        "cleanup() -> receive stop -> ok end.\n"
    )
    subprocess.run(  # noqa: S603
        [  # noqa: S607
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
    return _DIRECTORY.name


def run_vm(expression: str) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(  # noqa: S603
        [  # noqa: S607
            "erl",
            "+S",
            "2:2",
            "+P",
            "1024",
            "-noshell",
            "-pa",
            compiled(),
            "-eval",
            expression,
        ],
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return result


def test_acknowledged_signals_request_the_drain_only_once() -> None:
    result = run_vm(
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
    assert "one request" in result.stdout


def test_exhaustion_before_the_signal_does_not_block_in_cleanup() -> None:
    run_vm(
        "{ok, nil} = albedo_sigterm:install(fun() -> ok end, 1),"
        + EXHAUST
        + ", ok = gen_event:sync_notify(erl_signal_server, sigterm),"
        "error(signal_did_not_stop_vm)."
    )


def test_exhaustion_after_the_signal_does_not_disable_the_final_halt() -> None:
    run_vm(
        "{ok, nil} = albedo_sigterm:install(fun() -> ok end, 1),"
        "ok = gen_event:sync_notify(erl_signal_server, sigterm),"
        + EXHAUST
        + ", receive after infinity -> ok end."
    )
