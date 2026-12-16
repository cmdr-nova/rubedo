"""Build the home a UI review starts from, from scratch.

Compiles a daemon snapshot and a web build, makes two small git workspaces,
then boots a private daemon on a fresh ALBEDO_HOME with the fake model from
replies.py and seeds named chats through the HTTP API. The daemon, the fake
model and home-matching processes are checked during cleanup. Cleanup failures
raise rather than reporting success. Run it from the checkout inside `nix develop`:

    python3 test/manual/ux/seed.py [--base /tmp/albedo-review]

Writes <base>/daemon, <base>/dist, <base>/ws and <base>/seed (the home kit.py
copies for each review run).
"""

import argparse
import json
import os
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from contextlib import ExitStack
from pathlib import Path
from typing import Any

from lifecycle_support import acquire_base, reap

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
CLI = ROOT / "cli/bin/albedo"
# Disable remote model-list refreshes and model-facts requests.
OFFLINE = {"models": {"refreshHours": 0}, "modelFacts": {"url": None}}
PROFILE = "ux"


def origin_root(root: Path = ROOT) -> Path | None:
    jj_repo = root / ".jj/repo"
    if jj_repo.is_file():
        raw = Path(jj_repo.read_text().strip())
        target = raw if raw.is_absolute() else (jj_repo.parent / raw).resolve()
        candidate = target.parents[1]
        if (candidate / "cli").is_dir():
            return candidate.resolve()
    git_entry = root / ".git"
    if git_entry.is_file():
        line = git_entry.read_text().strip()
        if line.startswith("gitdir:"):
            gitdir = Path(line.removeprefix("gitdir:").strip())
            if not gitdir.is_absolute():
                gitdir = (root / gitdir).resolve()
            candidate = gitdir.parents[2]
            if (candidate / "cli").is_dir():
                return candidate.resolve()
    return None


def find_cli(base: Path | None = None, explicit: str | Path | None = None) -> Path:
    """ALBEDO_UX_CLI, else the first built one: this checkout's, the base's, a
    worktree's main checkout's, then the one on PATH."""
    chosen = explicit or os.environ.get("ALBEDO_UX_CLI")
    if chosen:
        resolved = shutil.which(str(chosen)) or str(Path(chosen).expanduser())
        path = Path(resolved)
        if path.is_file() and os.access(path, os.X_OK):
            return path.resolve()
        raise FileNotFoundError(f"configured albedo CLI is missing: {chosen}")
    candidates: list[Path] = [ROOT / "cli/bin/albedo"]
    if base is not None:
        candidates.append(base / "bin/albedo")
    origin = origin_root()
    if origin is not None:
        candidates.append(origin / "cli/bin/albedo")
    on_path = shutil.which("albedo")
    if on_path:
        candidates.append(Path(on_path))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate.resolve()
    raise FileNotFoundError(
        f"{CLI} is missing: go -C cli build -o bin/ ./cmd/albedo..."
    )


def dev_argv(*argv: str | Path) -> list[str]:
    """argv, through `nix develop -c` when its program isn't on PATH."""
    command = [str(a) for a in argv]
    program = command[0]
    ready = shutil.which(program) is not None and (
        program != "npm" or shutil.which("node") is not None
    )
    if ready or shutil.which("nix") is None:
        return command
    return ["nix", "develop", "-c", *command]


def web_deps_argv() -> list[str] | None:
    if (ROOT / "web/node_modules/.bin/vite").exists():
        return None
    return dev_argv(
        "npm",
        "--prefix",
        str(ROOT / "web"),
        "ci",
        "--prefer-offline",
        "--no-audit",
        "--no-fund",
    )


def web_build(dist: Path) -> list[str]:
    """The command that builds the web client into dist, never web/dist."""
    return dev_argv(
        "npm",
        "--prefix",
        str(ROOT / "web"),
        "run",
        "build",
        "--",
        "--outDir",
        str(dist),
        "--emptyOutDir",
    )


def daemon_env(home: Path, daemon: str, parent: int) -> dict[str, str]:
    """Create a private user home and return the review's environment overrides."""
    user_home = home.parent / "user-home"
    user_home.mkdir(parents=True, exist_ok=True)
    return {
        "HOME": str(user_home),
        "XDG_CONFIG_HOME": str(user_home / ".config"),
        "ALBEDO_HOME": str(home),
        "ALBEDO_DAEMON": daemon,
        # Match the E2E harness: private daemons never consult the host's user
        # manager, which may be unavailable in CI or control a developer's daemon.
        "ALBEDO_SYSTEMCTL": str(user_home / "no-systemctl"),
        "ALBEDO_LAUNCHCTL": str(user_home / "no-launchctl"),
        "ALBEDO_PARENT_PID": str(parent),
        "ALBEDO_NO_BROWSER": "1",
        "ALBEDO_PRELOAD": "0",
        "ALBEDO_STANDBY": "0",
        "ALBEDO_KERNEL_GRACE_SECONDS": "5",
    }


def fake_model_argv() -> tuple[list[str], dict[str, str]]:
    """Return fake_provider.py argv after the interpreter and its extra env."""
    return (
        [str(ROOT / "e2e/fake_provider.py"), str(HERE / "replies.py")],
        {"PYTHONPATH": f"{ROOT / 'e2e'}:{HERE}"},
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
    (
        "a huge chat",
        "beta",
        [
            "long please",
            "show me some code",
            "a table please",
            "run a tool",
            "edit the files",
            "think about where this goes",
        ]
        * 10,
    ),
    # Many short rows, for the range a scroll draws to change often.
    (
        "a brisk chat",
        "beta",
        ["run a tool" if i % 4 == 0 else f"brief {i}" for i in range(120)],
    ),
    *(
        (f"short {n}", "alpha" if i % 2 else "beta", ["hi"])
        for i, n in enumerate(["one", "two", "three", "four", "five"])
    ),
]


def operation_id() -> str:
    """A UUIDv7, the identity the daemon wants for a new session or input."""
    bits = (int(time.time() * 1000) << 80) | (7 << 76) | secrets.randbits(76)
    return str(uuid.UUID(int=(bits & ~(3 << 62)) | (2 << 62)))


def sh(*argv: str | Path, **kwargs: Any) -> str:
    try:
        return subproc.run(
            [str(a) for a in argv], check=True, capture_output=True, text=True, **kwargs
        ).stdout
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        for label, output in (("stdout", error.stdout), ("stderr", error.stderr)):
            if output:
                text = (
                    output.decode(errors="replace")
                    if isinstance(output, bytes)
                    else output
                )
                error.add_note(f"{label}:\n{text}")
        raise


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

    def __init__(self, home: Path, env: dict[str, str], cli: Path = CLI) -> None:
        self.home, self.env, self.cli = home, env, cli

    def start(self) -> None:
        sh(self.cli, "daemon", env=self.env)
        self.connect()

    def connect(self) -> None:
        """Reach the daemon already running on this home."""
        connection = json.loads((self.home / "daemon.json").read_text())
        self.base = f"http://127.0.0.1:{connection['port']}"
        self.token = connection["token"]

    def api(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[Any, Any]:
        if not self.base.startswith("http://"):
            raise ValueError(f"unsupported seed daemon URL: {self.base}")
        request = urllib.request.Request(
            "http://" + self.base.removeprefix("http://") + path,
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
        with urllib.request.build_opener().open(request, timeout=30) as response:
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
        _, headers = self.api("GET", f"/sessions/{session}/configuration")
        self.api(
            "PATCH",
            f"/sessions/{session}/configuration",
            {"name": name},
            {"If-Match": headers["ETag"]},
        )

    def stop(self) -> None:
        failures: list[Exception] = []
        try:
            sh(self.cli, "daemon", "--stop", env=self.env, timeout=60)
        except Exception as error:  # noqa: BLE001
            failures.append(error)
        try:
            remaining = reap(self.home)
            if remaining:
                failures.append(
                    RuntimeError(f"home-matching processes remain: {remaining}")
                )
        except Exception as error:  # noqa: BLE001
            failures.append(error)
        if failures:
            raise ExceptionGroup("seed daemon cleanup incomplete", failures)


def fake_model(env: dict[str, str]) -> tuple[subprocess.Popen[str], str]:
    """Start fake_provider.py on replies.py; returns it and its base URL."""
    argv, extra = fake_model_argv()
    process = subproc.popen(
        [sys.executable, *argv],
        env={**env, **extra},
        stdout=subprocess.PIPE,
        text=True,
    )
    assert process.stdout
    try:
        url = process.stdout.readline().strip()
        if not url.startswith("http://"):
            raise RuntimeError("fake provider exited without a URL")
    except BaseException:
        stop_process(process)
        raise
    else:
        return process, url


def stop_process(process: subprocess.Popen[str]) -> None:
    process.terminate()
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=10)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--base",
        type=Path,
        default=Path(os.environ.get("ALBEDO_UX", "/tmp/albedo-review")),
    )
    base = parser.parse_args().base.resolve()
    with acquire_base(base, exclusive=True):
        active = list((base / "runs").glob("*/.active"))
        if active:
            raise RuntimeError(f"unfinished review runs prevent reseeding: {active}")
        seed(base)


def seed(base: Path) -> None:
    try:
        cli = find_cli(base)
    except FileNotFoundError as error:
        raise SystemExit(str(error)) from None
    base.mkdir(parents=True, exist_ok=True)
    (base / "bin").mkdir(exist_ok=True)
    pinned_cli = base / "bin/albedo"
    if cli.resolve() != pinned_cli.resolve():
        for name in ("albedo-server", "albedo-web", "albedo-tui", "albedo-acp"):
            component = cli.with_name(name)
            destination = pinned_cli.with_name(name)
            if component.is_file():
                component.copy(destination, preserve_metadata=True)
            else:
                destination.unlink(missing_ok=True)
        cli.copy(pinned_cli, preserve_metadata=True)
    print("daemon snapshot", flush=True)
    executable = sh(
        *dev_argv(ROOT / "test/snapshot-daemon.sh", base / "daemon"), cwd=ROOT
    ).strip()
    deps = web_deps_argv()
    if deps is not None:
        print("web dependencies", flush=True)
        sh(*deps, cwd=ROOT)
    print("web build", flush=True)
    sh(*web_build(base / "dist"), cwd=ROOT)
    for name in ("alpha", "beta"):
        workspace(base / "ws" / name)

    home = base / "seed"
    shutil.rmtree(home, ignore_errors=True)
    home.mkdir()
    env = {**os.environ, **daemon_env(home, executable, os.getpid())}
    with ExitStack() as cleanup:
        fake, url = fake_model(env)
        cleanup.callback(stop_process, fake)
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
        daemon = Daemon(home, env, cli=pinned_cli)
        cleanup.callback(daemon.stop)
        daemon.start()
        for name, where, messages in CHATS:
            session = daemon.chat(base / "ws" / where)
            for message in messages:
                daemon.say(session, message)
            daemon.name(session, name)
            print("seeded", name, flush=True)
    print(home)


if __name__ == "__main__":
    main()
