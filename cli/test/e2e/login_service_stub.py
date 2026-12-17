#!/usr/bin/env python3
"""Stand in for the login manager while running its real service command."""

import contextlib
import json
import os
import plistlib
import select
import shlex
import shutil
import signal
import subprocess
import sys
from pathlib import Path

root = Path(os.environ["ALBEDO_HOME"])
args = [arg for arg in sys.argv[1:] if arg != "--user"]
command = args[0]
service_name = next(
    (
        Path(arg).name.removesuffix(".plist")
        for arg in args
        if Path(arg).name.startswith("systems.albedo.")
        or Path(arg).name == "albedo.service"
    ),
    args[-1],
)
role = (
    Path(service_name).name.split(".")[2].split("-")[0]
    if service_name.startswith("systems.albedo.")
    else "daemon"
    if service_name == "albedo.service"
    else "proxy"
)
state = root / (role + "-service-stub.json")


def started(pid: int) -> str | None:
    """When process `pid` started, or None when there is none. A pid the
    system hands out again after the service exited has another start, so
    a recorded pid is signalled only while its start still matches: the
    stub runs beside every other suite of the gate, and a stale pid could
    belong to any of their processes."""
    try:
        stat = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
        return stat.rsplit(") ", 1)[1].split()[19]
    except OSError, IndexError:
        pass
    if sys.platform == "darwin":
        ps = shutil.which("ps")
        if ps is None:
            return None
        found = subprocess.run(  # noqa: S603
            [ps, "-o", "lstart=", "-p", str(pid)],
            capture_output=True,
            text=True,
            check=False,
        ).stdout.strip()
        return found or None
    return None


def _spawn_logged(
    argv: list[str], env: dict[str, str], log_path: Path
) -> subprocess.Popen[bytes]:
    with log_path.open("ab") as log:
        return subprocess.Popen(  # noqa: S603
            argv, env=env, stdout=log, stderr=log, start_new_session=True
        )


def recorded(child: int) -> dict[str, object]:
    """The fields that identify a service process the stub started."""
    return {"pid": child, "started": started(child)}


def same(record: dict[str, object]) -> bool:
    """Whether the record's process is still the one the stub started."""
    pid = record.get("pid")
    return isinstance(pid, int) and bool(pid) and started(pid) == record.get("started")


if sys.platform == "linux":

    def stop_linux_service(pid: int, record: dict[str, object]) -> None:
        fd = os.pidfd_open(pid)
        try:
            if not same(record):
                return
            poller = select.poll()
            poller.register(fd, select.POLLIN)
            signal.pidfd_send_signal(fd, signal.SIGTERM)
            if not poller.poll(6000):
                sys.exit("service did not exit")
        finally:
            os.close(fd)


elif sys.platform == "darwin":

    def stop_darwin_service(pid: int, record: dict[str, object]) -> None:
        with contextlib.closing(select.kqueue()) as queue:
            watch = select.kevent(
                pid,
                filter=select.KQ_FILTER_PROC,
                flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                fflags=select.KQ_NOTE_EXIT,
            )
            queue.control([watch], 0)
            if same(record):
                os.kill(pid, signal.SIGTERM)
                if not queue.control(None, 1, 6):
                    sys.exit("service did not exit")


def stop_service(record: dict[str, object]) -> None:
    pid = record.get("pid")
    if not isinstance(pid, int) or not same(record):
        return
    try:
        if sys.platform == "linux":
            stop_linux_service(pid, record)
        elif sys.platform == "darwin":
            stop_darwin_service(pid, record)
    except ProcessLookupError:
        pass


with (root / "service-stub.log").open("a") as log:
    log.write(json.dumps(args) + "\n")
if (root / "service-stub-fail").exists():
    sys.exit("service manager unavailable")

if role == "daemon" or command == "daemon-reload":
    import hashlib

    default_name = (
        "systems.albedo.daemon-"
        + hashlib.sha256(str(root).encode()).hexdigest()[:16]
        + ".service"
    )
    name = default_name if command == "daemon-reload" else service_name
    path = (
        Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config")))
        / "systemd/user"
        / name
    )
    loaded = root / "daemon-unit-loaded"
    enabled = root / "daemon-unit-enabled"
    daemon_state = root / "daemon-service-stub.json"
    record = json.loads(daemon_state.read_text()) if daemon_state.exists() else {}

    def live(pid: int | None) -> bool:
        if not pid or not same(record):
            return False
        try:
            # An exited, unreaped process is a zombie with one thread. A Go
            # process that execs from a thread other than its leader shows the
            # leader as a zombie too, until the exec completes, but the exec'ing
            # thread still counts: systemd keeps that main PID running.
            fields = (
                Path(f"/proc/{pid}/stat")
                .read_text(encoding="utf-8")
                .rsplit(") ", 1)[1]
                .split()
            )
            if fields[0] == "Z" and int(fields[17]) <= 1:
                return False
        except FileNotFoundError:
            pass
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        else:
            return True

    if command == "daemon-reload":
        if path.exists():
            loaded.write_text(path.read_text())
        else:
            loaded.unlink(missing_ok=True)
        sys.exit(0)
    if command == "show":
        data = loaded.read_text() if loaded.exists() and name == default_name else ""
        pid = (
            record.get("pid", 0)
            if name == default_name and live(record.get("pid"))
            else 0
        )
        values = {
            "LoadState": "loaded" if data else "not-found",
            "ActiveState": "active" if pid else "inactive",
            "SubState": "running" if pid else "dead",
            "MainPID": str(pid),
            "Job": "",
            "FragmentPath": str(path) if data else "",
            "UnitFileState": "enabled" if enabled.exists() else "disabled",
            "InvocationID": record.get("invocation", "") if pid else "",
            "NeedDaemonReload": "yes"
            if path.exists() and path.read_text() != data
            else "no",
            "Result": "success",
            "NRestarts": "0",
            "ExecMainStatus": "0",
        }
        if data:
            argv = shlex.split(
                next(
                    line[10:]
                    for line in data.splitlines()
                    if line.startswith("ExecStart=")
                )
            )
            argv[0] = argv[0].removeprefix(":")
            argv = [arg.replace("%%", "%") for arg in argv]
            env = [
                shlex.split(line[12:])[0].replace("%%", "%")
                for line in data.splitlines()
                if line.startswith("Environment=")
            ]
            values.update(
                {
                    "Type": "exec",
                    "ExitType": "main",
                    "RemainAfterExit": "no",
                    "DropInPaths": "",
                    "TriggeredBy": "",
                    "ExecCondition": "",
                    "ExecStartPre": "",
                    "ExecStartPost": "",
                    "ExecStop": "",
                    "ExecStopPost": "",
                    "EnvironmentFiles": "",
                    "KillMode": "process",
                    "Restart": "on-failure",
                    "RestartPreventExitStatus": "75 78",
                    "RestartForceExitStatus": "",
                    "KillSignal": "15",
                    "SendSIGHUP": "no",
                    "SendSIGKILL": "yes",
                    "FinalKillSignal": "9",
                    "TimeoutStopUSec": "45s",
                    "TimeoutStopFailureMode": "terminate",
                    "RestartUSec": "3s",
                    "StartLimitIntervalUSec": "1min",
                    "StartLimitBurst": "5",
                    "StandardOutput": "append",
                    "StandardError": "append",
                    "ExecStart": "{ path="
                    + argv[0]
                    + " ; argv[]="
                    + " ".join(argv)
                    + " ; ignore_errors=no ; }",
                    "Environment": " ".join(json.dumps(entry) for entry in env),
                }
            )
        for key, value in values.items():
            print(key + "=" + value)
        sys.stdout.flush()
        sys.exit(0)
    if command in {"enable", "disable", "reset-failed"}:
        if command == "enable":
            enabled.touch()
        elif command == "disable":
            enabled.unlink(missing_ok=True)
        sys.exit(0)
    if command == "start":
        if not live(record.get("pid")):
            data = loaded.read_text()
            argv = shlex.split(
                next(
                    line[10:]
                    for line in data.splitlines()
                    if line.startswith("ExecStart=")
                )
            )
            argv[0] = argv[0].removeprefix(":")
            argv = [arg.replace("%%", "%") for arg in argv]
            env = dict(os.environ)
            for line in data.splitlines():
                if line.startswith("Environment="):
                    key, value = shlex.split(line[12:])[0].split("=", 1)
                    env[key] = value.replace("%%", "%")
            child = _spawn_logged(argv, env, root / "daemon.log")
            daemon_state.write_text(
                json.dumps(
                    recorded(child.pid)
                    | {"invocation": str(child.pid), "path": str(path)}
                )
            )
        sys.exit(0)
    if command == "stop":
        if live(record.get("pid")):
            os.kill(record["pid"], signal.SIGTERM)
        sys.exit(0)

record = json.loads(state.read_text()) if state.exists() else {}
command = args[0]
if command == "show" and "--property=DropInPaths" in args:
    sys.exit(0)
if command == "show" and "--property=LoadState,FragmentPath,Environment" in args:
    # The loaded definition is the unit file: the stub reloads on every call.
    unit = (
        Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config")))
        / "systemd/user"
        / service_name
    )
    if not unit.exists():
        print("LoadState=not-found")
        sys.exit(0)
    env = [
        shlex.split(line.removeprefix("Environment="))[0].replace("%%", "%")
        for line in unit.read_text().splitlines()
        if line.startswith("Environment=")
    ]
    print("LoadState=loaded")
    print("FragmentPath=" + str(unit))
    print("Environment=" + " ".join(json.dumps(entry) for entry in env))
    sys.exit(0)
if command == "show" and "--property=ActiveState" in args:
    print("active" if record else "inactive")
    sys.exit(0)
if command == "show" and "--property=UnitFileState" in args:
    print("enabled" if (root / (role + "-enabled")).exists() else "disabled")
    sys.exit(0)
if command == "print":
    if record:
        lines = [args[-1] + " = {", "\tstate = running"]
        plist = Path(record.get("path", ""))
        if plist.suffix == ".plist" and plist.exists():
            env = plistlib.loads(plist.read_bytes())["EnvironmentVariables"]
            lines += ["\tpath = " + str(plist), "\tenvironment = {"]
            lines += ["\t\t" + key + " => " + value for key, value in env.items()]
            lines.append("\t}")
        print("\n".join([*lines, "}"]))
    sys.exit(0 if record else 113)
if command in {"stop", "bootout"}:
    stop_service(record)
    state.unlink(missing_ok=True)
    sys.exit(0)
if command == "disable":
    (root / (role + "-enabled")).unlink(missing_ok=True)
    sys.exit(0)
if command == "daemon-reload":
    sys.exit(0)
if command == "enable":
    (root / (role + "-enabled")).touch()
if command in {"start", "kickstart"} and record:
    sys.exit(0)
if command == "bootstrap":
    path = Path(args[2])
else:
    name = args[-1]
    if sys.platform == "darwin":
        path = (
            Path.home() / "Library" / "LaunchAgents" / (name.split("/")[-1] + ".plist")
        )
    else:
        path = (
            Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config")))
            / "systemd"
            / "user"
            / name
        )
if path.suffix == ".plist":
    data = plistlib.loads(path.read_bytes())
    argv = data["ProgramArguments"]
    env = os.environ | data["EnvironmentVariables"]
else:
    lines = path.read_text().splitlines()
    argv = shlex.split(
        next(
            line.removeprefix("ExecStart=")
            for line in lines
            if line.startswith("ExecStart=")
        )
    )
    env = dict(os.environ)
    for line in lines:
        if line.startswith("Environment="):
            key, value = shlex.split(line.removeprefix("Environment="))[0].split("=", 1)
            env[key] = value.replace("%%", "%")
    argv = [arg.replace("%%", "%") for arg in argv]
process = _spawn_logged(argv, env, root / (role + ".log"))
state.write_text(json.dumps(recorded(process.pid) | {"path": str(path)}))
