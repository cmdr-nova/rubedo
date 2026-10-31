"""Build the home a UI review starts from, from scratch.

Compiles a daemon snapshot and a web build, makes two small git workspaces,
then boots a private daemon on a fresh ALBEDO_HOME with the fake model from
replies.py and seeds named chats through the HTTP API. The daemon, the fake
model and every kernel are stopped before it exits. Run it from the checkout,
inside `nix develop`:

    python3 test/manual/ux/seed.py [--base /tmp/albedo-review]

Writes <base>/daemon, <base>/dist, <base>/ws and <base>/seed (the home kit.py
copies for each review run).
"""

from __future__ import annotations

import argparse
import json
import os
import secrets
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
CLI = ROOT / "cli/bin/albedo"
# Keeps the daemon off the network, as the e2e harness does.
OFFLINE = {"models": {"refreshHours": 0}, "cacheTtl": {"url": None}}
PROFILE = "ux"


def web_build(dist: Path) -> list[str]:
    """The command that builds the web client into dist, never web/dist."""
    return [
        "npm", "--prefix", str(ROOT / "web"), "run", "build", "--",
        "--outDir", str(dist), "--emptyOutDir",
    ]  # fmt: skip


def daemon_env(home: Path, daemon: str, parent: int) -> dict[str, str]:
    """What a review daemon needs on top of the caller's environment."""
    return {
        "ALBEDO_HOME": str(home),
        "ALBEDO_DAEMON": daemon,
        "ALBEDO_PARENT_PID": str(parent),
        "ALBEDO_NO_BROWSER": "1",
        "ALBEDO_PRELOAD": "0",
        "ALBEDO_KERNEL_GRACE_SECONDS": "5",
    }


def fake_model_argv() -> tuple[list[str], dict[str, str]]:
    """fake_provider.py on replies.py: its argv after the interpreter, and its extra env."""
    return (
        [str(ROOT / "test/e2e/fake_provider.py"), str(HERE / "replies.py")],
        {"PYTHONPATH": f"{ROOT / 'test/e2e'}:{HERE}"},
    )


# (name, workspace, messages): the reply each message gets is in replies.py.
CHATS = [
    ("hello chat", "alpha", ["hi there"]),
    (
        "markdown, code and tables",
        "alpha",
        [
            "what's a section?",
            "show me some code",
            "a table please",
            "think about where this goes",
        ],
    ),
    (
        "a very long chat",
        "alpha",
        ["long please", "long again", "and long once more", "hi"],
    ),
    ("tools and file edits", "beta", ["run a tool", "edit the files", "hi"]),
    ("a failing turn", "beta", ["this will fail"]),
    *(
        (f"short {n}", "alpha" if i % 2 else "beta", ["hi"])
        for i, n in enumerate(["one", "two", "three", "four", "five"])
    ),
]


def operation_id() -> str:
    """A UUIDv7, the identity the daemon wants for a new session or input."""
    bits = (int(time.time() * 1000) << 80) | (7 << 76) | secrets.randbits(76)
    return str(uuid.UUID(int=(bits & ~(3 << 62)) | (2 << 62)))


def sh(*argv: str | Path, **kwargs) -> str:
    return subprocess.run(
        [str(a) for a in argv], check=True, capture_output=True, text=True, **kwargs
    ).stdout


def workspace(path: Path) -> None:
    shutil.rmtree(path, ignore_errors=True)
    (path / "src").mkdir(parents=True)
    (path / "src/app.ts").write_text(
        "export function greet(name: string) {\n  return `hello ${name}`;\n}\n"
    )
    (path / "README.md").write_text(f"# {path.name}\n\na workspace for the ui review\n")
    sh("git", "init", "-q", cwd=path)
    sh("git", "add", ".", cwd=path)
    sh(
        "git",
        "-c",
        "user.email=ux@albedo",
        "-c",
        "user.name=ux",
        "commit",
        "-qm",
        "init",
        cwd=path,
    )


class Daemon:
    """The seed's private daemon, reached with the token in its daemon.json."""

    def __init__(self, home: Path, env: dict[str, str]):
        self.home, self.env = home, env

    def start(self) -> None:
        sh(CLI, "daemon", env=self.env)
        connection = json.loads((self.home / "daemon.json").read_text())
        self.base = f"http://127.0.0.1:{connection['port']}"
        self.token = connection["token"]

    def api(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        headers: dict | None = None,
    ):
        request = urllib.request.Request(
            self.base + path,
            data=None if body is None else json.dumps(body).encode(),
            method=method,
            headers={
                "Authorization": "Bearer " + self.token,
                "Content-Type": "application/merge-patch+json"
                if method == "PATCH"
                else "application/json",
                **(headers or {}),
            },
        )
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response), response.headers

    def chat(self, workspace: Path) -> str:
        session = operation_id()
        body = {"kind": "new", "workspace": str(workspace), "provider_profile": PROFILE}
        self.api("PUT", f"/sessions/{session}", body, {"If-None-Match": "*"})
        return session

    def say(self, session: str, message: str) -> None:
        self.api(
            "PUT",
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": message},
        )
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            try:
                snapshot, _ = self.api("GET", f"/sessions/{session}?tail=0")
            except urllib.error.HTTPError as failure:
                if failure.code != 503:
                    raise
            else:
                if (
                    snapshot["status"]["phase"] == "idle"
                    and not snapshot["pending_inputs"]
                ):
                    return
            time.sleep(0.2)
        raise SystemExit(f"{session} did not settle after {message!r}")

    def name(self, session: str, name: str) -> None:
        _, headers = self.api("GET", f"/sessions/{session}?view=configuration")
        self.api(
            "PATCH",
            f"/sessions/{session}?view=configuration",
            {"name": name},
            {"If-Match": headers["ETag"]},
        )

    def stop(self) -> None:
        subprocess.run(
            [str(CLI), "daemon", "--stop"], env=self.env, capture_output=True
        )
        reap(self.home)


def reap(home: Path) -> list[str]:
    """Stop every process whose environment names this home: the daemon's
    kernels run detached and outlive it. Returns what it signalled."""
    listing = subprocess.run(
        ["ps", "-axeww", "-E", "-o", "pid=,command="], capture_output=True, text=True
    ).stdout
    found = []
    for line in listing.splitlines():
        if f"ALBEDO_HOME={home} " in line + " " and int(line.split()[0]) != os.getpid():
            found.append(line[:160])
            try:
                os.kill(int(line.split()[0]), signal.SIGTERM)
            except ProcessLookupError:
                pass
    return found


def fake_model(env: dict[str, str]) -> tuple[subprocess.Popen, str]:
    """Start fake_provider.py on replies.py; returns it and its base URL."""
    argv, extra = fake_model_argv()
    process = subprocess.Popen(
        [sys.executable, *argv],
        env={**env, **extra},
        stdout=subprocess.PIPE,
        text=True,
    )
    assert process.stdout
    return process, process.stdout.readline().strip()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--base",
        type=Path,
        default=Path(os.environ.get("ALBEDO_UX", "/tmp/albedo-review")),
    )
    base = parser.parse_args().base.resolve()
    if not CLI.exists():
        raise SystemExit(
            f"{CLI} is missing: go -C cli build -o bin/albedo ./cmd/albedo"
        )
    base.mkdir(parents=True, exist_ok=True)
    print("daemon snapshot", flush=True)
    executable = sh(ROOT / "test/snapshot-daemon.sh", base / "daemon").strip()
    print("web build", flush=True)
    sh(*web_build(base / "dist"))
    for name in ("alpha", "beta"):
        workspace(base / "ws" / name)

    home = base / "seed"
    shutil.rmtree(home, ignore_errors=True)
    home.mkdir()
    env = {**os.environ, **daemon_env(home, executable, os.getpid())}
    fake, url = fake_model(env)
    provider = {
        "extension": "openai",
        "baseUrl": url,
        "apiKey": "ux",
        "model": PROFILE,
        "protocol": "chat_completions",
    }
    (home / "config.json").write_text(
        json.dumps({"providers": {PROFILE: provider}, "active": PROFILE})
    )
    (home / "extensions.json").write_text(json.dumps(OFFLINE))
    daemon = Daemon(home, env)
    try:
        daemon.start()
        for name, where, messages in CHATS:
            session = daemon.chat(base / "ws" / where)
            for message in messages:
                daemon.say(session, message)
            daemon.name(session, name)
            print("seeded", name, flush=True)
    finally:
        daemon.stop()
        fake.terminate()
    print(home)


if __name__ == "__main__":
    main()
