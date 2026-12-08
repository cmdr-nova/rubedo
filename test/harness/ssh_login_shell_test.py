"""A remote login shell that is not POSIX (`nu`, `fish`, `tcsh`) must still run
the command albedo sends it. Real hosts with those shells are not in the test
environment, so every remote command would fail there as it did on
`regent@astaroth`: `-c` quoted POSIX redirections into `$SHELL`, and nu cannot
parse `exec 1>&3 2>&4`, so a login shell exits 1 with no output at all."""

import os
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_ssh

SCRIPT = "cat; echo to-stdout; echo to-stderr >&2; exit 3"


def stand_in_shell(directory: Path, *, motd: str = "") -> str:
    """A shell that takes -l -c like nu and refuses POSIX redirection in it."""
    path = directory / "nu-stand-in"
    lines = ["#!/bin/sh", "shift", "shift"]
    if motd:
        lines.append(f'echo "{motd}"')
    lines.append('case "$1" in *">"*) echo "nu: refused: $1" >&2; exit 91 ;; esac')
    lines.append('exec /bin/sh -c "$1"')
    path.write_text("\n".join(lines) + "\n")
    path.chmod(0o755)
    return str(path)


def run_command(
    shell: str, command: str, **env: str
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603
        ["/bin/sh", "-c", command],
        input="from-stdin\n",
        text=True,
        capture_output=True,
        env={**os.environ, "SHELL": shell, **env},
        timeout=30,
        check=False,
    )


def test_a_login_shell_that_is_not_posix_still_runs_the_command() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        shell = stand_in_shell(Path(scratch), motd="Welcome to astaroth")
        done = run_command(shell, albedo_ssh.in_login_shell(SCRIPT))
    assert done.returncode == 3, done.stderr
    assert done.stdout == "from-stdin\nto-stdout\n"
    assert done.stderr == "to-stderr\n"


def test_a_posix_login_shell_still_passes_stdin_through() -> None:
    done = run_command("/bin/sh", albedo_ssh.in_login_shell(SCRIPT))
    assert done.returncode == 3
    assert done.stdout == "from-stdin\nto-stdout\n"
    assert done.stderr == "to-stderr\n"


def test_the_script_leaves_no_temporary_file() -> None:
    # A directory of its own: other suites run these scripts in /tmp too.
    with tempfile.TemporaryDirectory() as scratch:
        done = run_command("/bin/sh", albedo_ssh.in_login_shell("true"), TMPDIR=scratch)
        assert done.returncode == 0, done.stderr
        assert list(Path(scratch).iterdir()) == []


def test_a_script_holding_the_heredoc_delimiter_is_delivered_verbatim() -> None:
    # The heredoc that carries the script ends at its delimiter on a line
    # of its own, so a script that holds that line truncated delivery to
    # an empty run. The delimiter must move out of the script's way.
    payload = "before\nALBEDO-REMOTE\nALBEDO-REMOTE-x\nafter"
    script = "printf %s " + shlex.quote(payload)
    done = run_command("/bin/sh", albedo_ssh.in_login_shell(script))
    assert done.returncode == 0, done.stderr
    assert done.stdout == payload
