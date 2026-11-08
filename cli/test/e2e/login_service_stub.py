#!/usr/bin/env python3
"""Stand in for the login manager while running its real service command."""

import json
import os
from pathlib import Path
import plistlib
import shlex
import signal
import subprocess
import sys
import time

root = Path(os.environ["ALBEDO_HOME"])
args = [arg for arg in sys.argv[1:] if arg != "--user"]
command = args[0]
service_name = next(
    (
        Path(arg).name.removesuffix(".plist")
        for arg in args
        if Path(arg).name.startswith("systems.albedo.")
    ),
    args[-1],
)
role = (
    Path(service_name).name.split(".")[2].split("-")[0]
    if service_name.startswith("systems.albedo.")
    else "proxy"
)
state = root / (role + "-service-stub.json")
with (root / "service-stub.log").open("a") as log:
    log.write(json.dumps(args) + "\n")
if (root / "service-stub-fail").exists():
    sys.exit("service manager unavailable")
if role == "daemon" or command == "daemon-reload":
    import hashlib

    name = (
        "systems.albedo.daemon-"
        + hashlib.sha256(str(root).encode()).hexdigest()[:16]
        + ".service"
    )
    path = (
        Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config")))
        / "systemd/user"
        / name
    )
    loaded = root / "daemon-unit-loaded"
    enabled = root / "daemon-unit-enabled"
    daemon_state = root / "daemon-service-stub.json"
    record = json.loads(daemon_state.read_text()) if daemon_state.exists() else {}

    def live(pid):
        if not pid:
            return False
        try:
            if Path(f"/proc/{pid}/stat").read_text().split(") ", 1)[1].startswith("Z"):
                return False
        except FileNotFoundError:
            pass
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False

    if command == "daemon-reload":
        if path.exists():
            loaded.write_text(path.read_text())
        else:
            loaded.unlink(missing_ok=True)
        fault = root / "reload-fault.json"
        if fault.exists():
            options = json.loads(fault.read_text())
            fault.unlink()
            if options.get("external_edit"):
                with path.open("a") as edited:
                    edited.write("# external edit\n")
            if options.get("manager_unavailable"):
                (root / "service-stub-fail").touch()
            sys.exit("reload reply failed")
        sys.exit(0)
    if command == "show":
        data = loaded.read_text() if loaded.exists() else ""
        pid = record.get("pid", 0) if live(record.get("pid")) else 0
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
                    "ExecStartPre": "",
                    "ExecStartPost": "",
                    "ExecStop": "",
                    "ExecStopPost": "",
                    "EnvironmentFiles": "",
                    "KillMode": "process",
                    "Restart": "on-failure",
                    "RestartPreventExitStatus": "75",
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
        override = root / "daemon-properties.json"
        if override.exists():
            values.update(json.loads(override.read_text()))
        if not pid and record and (root / "replacement-on-exit").exists():
            values["InvocationID"] = "replacement-invocation"
        for key, value in values.items():
            print(key + "=" + value)
        sys.exit(0)
    if command in {"enable", "disable", "reset-failed"}:
        if command == "enable":
            enabled.touch()
        elif command == "disable":
            enabled.unlink(missing_ok=True)
        if (root / ("fail-after-" + command)).exists():
            sys.exit("command partially applied")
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
            with (root / "daemon.log").open("ab") as log:
                child = subprocess.Popen(
                    argv, env=env, stdout=log, stderr=log, start_new_session=True
                )
            daemon_state.write_text(
                json.dumps(
                    {"pid": child.pid, "invocation": str(child.pid), "path": str(path)}
                )
            )
        gate = root / "start-reply-gate"
        if gate.exists():
            (root / "start-submitted").touch()
            with gate.open() as stream:
                stream.read()
        if (root / "fail-after-start").exists():
            sys.exit("start submitted but reply failed")
        sys.exit(0)
    if command == "stop":
        if live(record.get("pid")):
            os.kill(record["pid"], signal.SIGTERM)
        sys.exit(0)

record = json.loads(state.read_text()) if state.exists() else {}
command = args[0]
if command == "print":
    sys.exit(0 if record else 113)
if command in {"stop", "bootout"}:
    if record:
        os.kill(record["pid"], signal.SIGTERM)
        for _ in range(300):
            if not (root / (role + ".json")).exists():
                break
            time.sleep(0.02)
        state.unlink()
    sys.exit(0)
if command in {"disable", "daemon-reload"}:
    sys.exit(0)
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
with (root / (role + ".log")).open("ab") as log:
    process = subprocess.Popen(
        argv, env=env, stdout=log, stderr=log, start_new_session=True
    )
state.write_text(json.dumps({"pid": process.pid, "path": str(path)}))
