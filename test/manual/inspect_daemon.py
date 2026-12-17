"""Run albedo_inspect against the live daemon, or inspect live Python kernels.

Start the daemon with ALBEDO_INSPECT=1 first for BEAM commands. Then:
  python3 test/manual/inspect_daemon.py cpu [seconds]
      where the VM's work goes (default 30)
  python3 test/manual/inspect_daemon.py report
      memory by process, binary and session
  python3 test/manual/inspect_daemon.py stacks
      where every albedo process is waiting now
  python3 test/manual/inspect_daemon.py peak [ms]
      memory high-water mark (default 5000)
  python3 test/manual/inspect_daemon.py eval EXPRESSION
      any expression run on the daemon; printed with ~p unless iodata
  python3 test/manual/inspect_daemon.py kernels
      list live Python kernel PIDs under $ALBEDO_HOME
  python3 test/manual/inspect_daemon.py kernel-cpu PID [seconds] [Tachyon args...]
      profile a live Python kernel with Python 3.15 profiling.sampling (default 10s)
  python3 test/manual/inspect_daemon.py kernel-tasks PID [--ps]
      show a live Python kernel's asyncio task tree (Python 3.14+ asyncio pstree/ps)

$ALBEDO_HOME (default ~/.albedo) says which daemon.
"""

import json
import os
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
from scenario_support.inspect_support import inspection_node

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import subproc

HOME = Path(os.environ.get("ALBEDO_HOME", Path.home() / ".albedo"))


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _live_kernels(home: Path) -> list[tuple[int, str, str]]:
    found: list[tuple[int, str, str]] = []
    for path in sorted(home.glob("*/*/identity.json")):
        try:
            data = json.loads(path.read_text())
        except OSError, json.JSONDecodeError:
            continue
        pid = data.get("pid")
        if isinstance(pid, int) and not isinstance(pid, bool) and _pid_alive(pid):
            found.append((pid, str(data.get("cwd", "")), str(path.parent)))
    return found


def _run_kernel_command(argv: list[str]) -> int | None:
    match argv:
        case ["kernels"]:
            for pid, cwd, run_dir in _live_kernels(HOME):
                print(f"{pid}\t{cwd}\t{run_dir}")
            return 0
        case ["kernel-cpu", pid, *rest]:
            duration = "10"
            extra = rest
            if rest and rest[0].isdigit():
                duration, extra = rest[0], rest[1:]
            cmd = [
                sys.executable,
                "-m",
                "profiling.sampling",
                "attach",
                "-a",
                "-d",
                duration,
                *extra,
                pid,
            ]
            return subproc.run(cmd, check=False).returncode
        case ["kernel-tasks", pid, *rest]:
            mode = "ps" if "--ps" in rest else "pstree"
            cmd = [sys.executable, "-m", "asyncio", mode, pid]
            return subproc.run(cmd, check=False).returncode
    return None


def node() -> str:
    pid = json.loads((HOME / "daemon.json").read_text())["pid"]
    try:
        return inspection_node(HOME, pid)
    except ValueError as error:
        sys.exit(str(error))


def expression(argv: list[str]) -> tuple[str, int]:
    """The call to make on the daemon, and how long to wait for it in seconds."""
    match argv:
        case ["cpu", *rest]:
            seconds = int(rest[0]) if rest else 30
            return f"albedo_inspect:cpu({seconds})", seconds + 30
        case ["report"]:
            return "albedo_inspect:report()", 60
        case ["stacks"]:
            return "albedo_inspect:stacks()", 60
        case ["peak", *rest]:
            ms = int(rest[0]) if rest else 5000
            return f"albedo_inspect:peak({ms})", ms // 1000 + 30
        case ["eval", text]:
            return text, 120
    sys.exit(__doc__)


def main() -> None:
    kernel_status = _run_kernel_command(sys.argv[1:])
    if kernel_status is not None:
        sys.exit(kernel_status)
    call, timeout = expression(sys.argv[1:])
    target = node()
    cookie = (HOME / "inspect.cookie").read_text().strip()
    program = (
        f"Value = case rpc:call('{target}', erlang, apply, [fun() -> {call} end, []], "
        f"{timeout * 1000}) of "
        '{badrpc, Reason} -> io_lib:format("badrpc ~p~n", [Reason]); '
        "V -> V end, "
        "io:put_chars(try iolist_to_binary(Value) "
        'catch _:_ -> io_lib:format("~p~n", [Value]) end), '
        "halt()."
    )
    result = subproc.run(
        [
            "erl",
            "+S",
            "1:1",
            "-sname",
            f"probe_{uuid.uuid4().hex[:12]}",
            "-setcookie",
            cookie,
            "-noshell",
            "-eval",
            program,
        ],
        capture_output=True,
        text=True,
        timeout=timeout + 15,
        check=False,
    )
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    sys.exit(result.returncode)


if __name__ == "__main__":
    main()
