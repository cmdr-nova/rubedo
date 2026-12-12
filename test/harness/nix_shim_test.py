"""How the nix shim rewrites a command line in a jj workspace without .git,
and what a cached dev shell must carry. Each rewrite case costs a real nix
evaluation end to end, and the mistakes are quiet: a lock file written over
the workspace's (`--inputs-from .` once wrote nixpkgs' empty lock into it),
a flake inserted into a command that takes none, or a lock written into the
main checkout the ref names. The carry cases run a fake nix whose
print-dev-env writes a script shaped like nix's own: a cached shell dropped
every variable whose value the capture's own environment already held
(mkShell's env.* among them), so `nix develop -c env` showed no CGO_ENABLED
and a cgo link failed."""

import contextlib
import functools
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from collections.abc import Generator
from pathlib import Path
from unittest import mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
from albedo_plugins.nix import albedo_nix
from albedo_plugins.nix.plugin import NIX

needs_nix = pytest.mark.skipif(
    shutil.which("nix") is None, reason="needs nix for its flag table"
)


@functools.cache
def flag_table() -> albedo_nix.FlagTable:
    nix = shutil.which("nix")
    assert nix is not None
    return albedo_nix.flag_table(nix)


@contextlib.contextmanager
def jj_workspace() -> Generator[Path]:
    """A jj workspace without .git whose flake the ref names as REF."""
    with (
        tempfile.TemporaryDirectory() as scratch,
        mock.patch.dict(os.environ, {"ALBEDO_HOME": scratch}),
        mock.patch.object(albedo_nix, "flake_ref", return_value="REF"),
    ):
        workspace = Path(scratch).resolve() / "ws"
        (workspace / ".jj").mkdir(parents=True)
        (workspace / "flake.nix").write_text("{ outputs = _: {}; }\n")
        yield workspace


def read(line: str) -> albedo_nix.Command:
    return albedo_nix.read(line.split(), flag_table())


def rewrite(line: str) -> str | None:
    with jj_workspace() as workspace:
        command = read(line)
        result = albedo_nix.rewritten(command, workspace)
        if result is None:
            return None
        lock = str(workspace / "flake.lock")
        return " ".join(result[0]).replace(lock, "LOCK")


@needs_nix
@pytest.mark.parametrize(
    ("line", "expected"),
    {
        "build": "build --output-lock-file LOCK REF",
        "-L build .#x": "-L build --output-lock-file LOCK REF#x",
        "run .#x ./arg": "run --output-lock-file LOCK REF#x ./arg",
        "flake update nixpkgs": (
            "flake update --output-lock-file LOCK --flake REF nixpkgs"
        ),
        "profile install .#x": "profile install --output-lock-file LOCK REF#x",
        # another flake is locked too: the workspace's lock is left alone
        "build .#a nixpkgs#b": "build --no-write-lock-file REF#a nixpkgs#b",
        "shell --inputs-from . nixpkgs#hello -c echo --not-a-nix-flag": (
            "shell --no-write-lock-file --inputs-from REF nixpkgs#hello "
            "-c echo --not-a-nix-flag"
        ),
        "why-depends .#a nixpkgs#b": (
            "why-depends --no-write-lock-file REF#a nixpkgs#b"
        ),
    }.items(),
)
def test_the_workspace_lock_is_written_only_for_the_workspace_flake(
    line: str, expected: str
) -> None:
    assert rewrite(line) == expected


@needs_nix
@pytest.mark.parametrize(
    "line",
    [
        "build nixpkgs#hello",
        "eval --expr 1",
        "eval",
        "build -f . hello",
        "store gc",
        "path-info --all",
        "flake show github:owner/repo",
    ],
)
def test_commands_that_name_no_local_flake_are_left_alone(line: str) -> None:
    assert rewrite(line) is None


@needs_nix
def test_the_formatter_runs_from_the_commit_at_the_flake_root() -> None:
    with jj_workspace() as workspace:
        command = read("fmt --impure src")
        result = albedo_nix.rewritten(command, workspace)
    assert result is not None
    words, environment = result
    assert words == [
        "run",
        "--output-lock-file",
        str(workspace / "flake.lock"),
        f"REF#formatter.{albedo_nix.system()}",
        "--impure",
        "--",
        "src",
    ]
    assert environment == {"PRJ_ROOT": str(workspace)}


@needs_nix
def test_committing_a_lock_into_the_main_checkout_is_refused() -> None:
    with pytest.raises(albedo_nix.NixError):
        rewrite("flake lock --commit-lock-file")


@needs_nix
@pytest.mark.parametrize("line", ["frobnicate .", "build --frobnicate"])
def test_unknown_commands_and_flags_go_to_nix_to_refuse(line: str) -> None:
    with pytest.raises(albedo_nix.Unreadable):
        read(line)


def test_an_advertised_name_takes_priority_over_its_alias() -> None:
    leaf = albedo_nix.FlagTable(flags={}, short={}, args=[], commands={})
    table: albedo_nix.FlagTable = {
        **leaf,
        "commands": {
            "shell": leaf,
            "env": {**leaf, "commands": {"shell": leaf}},
            "profile": {**leaf, "commands": {"install": leaf, "add": leaf}},
        },
    }
    for words in (["shell"], ["profile", "install"]):
        assert albedo_nix.read(words, table).path == words, words


def test_known_aliases_work_when_only_the_alternate_paths_are_advertised() -> None:
    install = albedo_nix.FlagTable(
        flags={}, short={}, args=["installables"], commands={}
    )
    shell: albedo_nix.FlagTable = {
        **install,
        "flags": {"command": 0},
        "short": {"c": "command"},
    }
    table: albedo_nix.FlagTable = {
        **install,
        "commands": {
            "profile": {**install, "commands": {"add": install}},
            "env": {**install, "commands": {"shell": shell}},
            "develop": shell,
        },
    }
    profile = albedo_nix.read(["profile", "install", ".#x"], table)
    assert profile.path == ["profile", "add"]
    for name, path in [("shell", ["env", "shell"]), ("dev-shell", ["develop"])]:
        command = albedo_nix.read([name, ".#x", "-c", "echo", "--flag"], table)
        assert command.path == path, name
        assert command.program == ["echo", "--flag"], name


def test_symlinked_home_and_second_shim_reach_real_nix_once() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary).resolve()
        first, second, real = (
            root / name / "shims" / "nix" for name in ("first", "second", "real")
        )
        for directory in (first, second):
            directory.mkdir(parents=True)
            (directory / "nix").write_text(NIX)
            (directory / "nix").chmod(0o755)
        alias = root / "home-link"
        alias.symlink_to(root / "first", target_is_directory=True)
        real.mkdir(parents=True)
        launches = root / "launches"
        # Bounds a broken resolver: each shim level starts this launcher once.
        launcher = root / "python"
        launcher.write_text(
            f"#!{sys.executable}\nimport os,sys\n"
            f"with open({str(launches)!r}, 'a+') as out:\n"
            "    out.write('x'); out.seek(0); count = len(out.read())\n"
            "if count > 6: sys.exit(99)\n"
            "os.execv(sys.executable, [sys.executable, *sys.argv[1:]])\n"
        )
        launcher.chmod(0o755)
        (real / "nix").write_text(
            "#!/bin/sh\n"
            'if [ "$1" = __dump-cli ]; then\n'
            """  echo '{"args": {"flags": {}, "args": [], "commands": {}}}'\n"""
            'else echo REAL-NIX "$@"; fi\n'
        )
        (real / "nix").chmod(0o755)
        environment = {
            **os.environ,
            "PATH": os.pathsep.join(
                [
                    str(alias / "shims" / "nix"),
                    str(second),
                    str(real),
                    os.environ.get("PATH", ""),
                ]
            ),
            "ALBEDO_HOME": str(root / "home"),
            "ALBEDO_SHIMS_PYTHON": str(launcher),
            "ALBEDO_SHIMS_LIB": str(Path(albedo_nix.__file__).parent),
        }
        result = subprocess.run(  # noqa: S603
            [str(first / "nix"), "--version"],
            env=environment,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        assert result.returncode == 0, result.stderr
        assert "REAL-NIX --version" in result.stdout
        assert launches.read_text() == "x"


def test_a_timed_out_helper_does_not_leave_its_child_running() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        pidfile = Path(temporary) / "pids"
        script = (
            "import os,subprocess,sys,time; from pathlib import Path; "
            "child=subprocess.Popen("
            "[sys.executable,'-c','import time; time.sleep(60)']); "
            f"Path({str(pidfile)!r}).write_text("
            "str(os.getpid())+' '+str(child.pid)); "
            "time.sleep(60)"
        )
        try:
            # The deadline must outlast the helper starting its child, which
            # a busy machine stretches past any fixed wait: grow it until
            # the helper got that far before it was stopped.
            pids: list[int] = []
            for deadline in (0.5, 2, 8, 30):
                with (
                    mock.patch.object(albedo_nix, "STEP_TIMEOUT", deadline),
                    pytest.raises(albedo_nix.NixError),
                ):
                    albedo_nix._step(
                        [sys.executable, "-c", script], None, "test helper"
                    )
                if pidfile.exists():
                    pids = [int(pid) for pid in pidfile.read_text().split()]
                if len(pids) == 2:
                    break
            parent, child = pids
            for pid in (parent, child):
                status = subprocess.run(  # noqa: S603
                    ["ps", "-o", "stat=", "-p", str(pid)],  # noqa: S607
                    capture_output=True,
                    text=True,
                    timeout=5,
                    check=False,
                ).stdout.strip()
                # Gone, a zombie, or (macOS `E`) killed and still being torn down.
                ended = not status or status.startswith("Z") or "E" in status
                assert ended, (pid, status)
        finally:
            if pidfile.exists():
                for pid in map(int, pidfile.read_text().split()):
                    with contextlib.suppress(ProcessLookupError):
                        os.kill(pid, signal.SIGKILL)


def test_exports_are_the_scripts_own() -> None:
    script = (
        'nix_saved_PATH="$PATH"\n'
        "PATH=''\n"
        "export PATH\n"
        "CC='clang'\n"
        "export CC\n"
        # assigned, not exported: the caller keeps theirs
        "HOME='/homeless-shelter'\n"
        "declare -a outputs=('out')\n"
        "f ()\n"
        "{\n"
        '    export SOURCE_DATE_EPOCH="$time";\n'  # a function body: does not run
        "}\n"
        'export NIX_LDFLAGS${role_post}+=" -L$1/lib";\n'
        'export NIX_BUILD_TOP="$(mktemp -d)"\n'
    )
    assert albedo_nix.exported(script) == {"CC", "NIX_BUILD_TOP"}


def test_a_matching_value_is_kept_only_when_the_shell_provides_it() -> None:
    change = albedo_nix.delta(
        {"CGO_ENABLED": "1", "TERM": "xterm"},
        {"CGO_ENABLED": "1", "TERM": "xterm"},
        frozenset({"CGO_ENABLED"}),
    )
    assert change["set"] == {"CGO_ENABLED": "1"}


SCRIPT = """\
nix_saved_PATH="$PATH"
nix_saved_XDG_DATA_DIRS="$XDG_DATA_DIRS"
PATH='/shell/bin'
export PATH
CGO_ENABLED='1'
export CGO_ENABLED
export CGO_LDFLAGS='-L/shell/lib'
shellHook='export HOOKED=from-hook'
export shellHook
PATH="$PATH${nix_saved_PATH:+:$nix_saved_PATH}"
XDG_DATA_DIRS="$XDG_DATA_DIRS${nix_saved_XDG_DATA_DIRS:+:$nix_saved_XDG_DATA_DIRS}"
export NIX_BUILD_TOP="$(mktemp -d -t nix-shell.XXXXXX)"
export TMP="$NIX_BUILD_TOP"
export TMPDIR="$NIX_BUILD_TOP"
export TEMP="$NIX_BUILD_TOP"
export TEMPDIR="$NIX_BUILD_TOP"
eval "${shellHook:-}"
"""

FAKE = """#!/bin/sh
while [ $# -gt 0 ]; do
  if [ "$1" = "--profile" ]; then profile=$2; shift; fi
  shift
done
cat > "$profile" <<'JSON'
{"variables": {}}
JSON
cat <<'RC'
"""


def test_a_capture_inside_the_shell_still_carries_its_exports() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        fake = Path(scratch, "nix")
        fake.write_text(FAKE + SCRIPT + "RC\n", encoding="utf-8")
        fake.chmod(0o755)
        with mock.patch.dict(os.environ, {"CGO_ENABLED": "1"}):
            change = albedo_nix.capture(
                str(fake), ["installable"], Path(scratch, "profile"), Path(scratch)
            )
        assert change["set"]["CGO_ENABLED"] == "1"
        assert change["set"]["CGO_LDFLAGS"] == "-L/shell/lib"
        assert change["set"]["HOOKED"] == "from-hook"
        assert "HOME" not in change["set"]
        assert change["prepend"]["PATH"] == "/shell/bin"
