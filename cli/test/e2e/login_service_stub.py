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
role = (
    Path(args[-1]).name.split(".")[2].split("-")[0]
    if args[0] not in {"daemon-reload"}
    else "proxy"
)
state = root / (role + "-service-stub.json")
with (root / "service-stub.log").open("a") as log:
    log.write(json.dumps(args) + "\n")
if (root / "service-stub-fail").exists():
    sys.exit("service manager unavailable")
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
