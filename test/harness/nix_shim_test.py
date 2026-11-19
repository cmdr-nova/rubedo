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

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_nix  # noqa: E402
import albedo_shims  # noqa: E402


@unittest.skipUnless(shutil.which("nix"), "needs nix for its flag table")
class RewriteTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.workspace = Path(scratch.name).resolve() / "ws"
        (self.workspace / ".jj").mkdir(parents=True)
        (self.workspace / "flake.nix").write_text("{ outputs = _: {}; }\n")
        os.environ["ALBEDO_HOME"] = scratch.name
        nix = shutil.which("nix")
        assert nix is not None
        self.table = albedo_nix.flag_table(nix)
        patch = mock.patch.object(albedo_nix, "flake_ref", return_value="REF")
        patch.start()
        self.addCleanup(patch.stop)

    def read(self, line: str) -> albedo_nix.Command:
        return albedo_nix.read(line.split(), self.table)

    def rewrite(self, line: str) -> str | None:
        command = self.read(line)
        result = albedo_nix.rewritten(command, self.workspace)
        if result is None:
            return None
        lock = str(self.workspace / "flake.lock")
        return " ".join(result[0]).replace(lock, "LOCK")

    def test_the_workspace_lock_is_written_only_for_the_workspace_flake(self):
        cases = {
            "build": "build --output-lock-file LOCK REF",
            "-L build .#x": "-L build --output-lock-file LOCK REF#x",
            "run .#x ./arg": "run --output-lock-file LOCK REF#x ./arg",
            "flake update nixpkgs": "flake update --output-lock-file LOCK --flake REF nixpkgs",
            "profile install .#x": "profile install --output-lock-file LOCK REF#x",
            # another flake is locked too: the workspace's lock is left alone
            "build .#a nixpkgs#b": "build --no-write-lock-file REF#a nixpkgs#b",
            "shell --inputs-from . nixpkgs#hello -c echo --not-a-nix-flag": (
                "shell --no-write-lock-file --inputs-from REF nixpkgs#hello "
                "-c echo --not-a-nix-flag"
            ),
            "why-depends .#a nixpkgs#b": "why-depends --no-write-lock-file REF#a nixpkgs#b",
        }
        for line, expected in cases.items():
            with self.subTest(line):
                self.assertEqual(self.rewrite(line), expected)

    def test_commands_that_name_no_local_flake_are_left_alone(self):
        for line in [
            "build nixpkgs#hello",
            "eval --expr 1",
            "eval",
            "build -f . hello",
            "store gc",
            "path-info --all",
            "flake show github:owner/repo",
        ]:
            with self.subTest(line):
                self.assertIsNone(self.rewrite(line))

    def test_the_formatter_runs_from_the_commit_at_the_flake_root(self):
        command = self.read("fmt --impure src")
        result = albedo_nix.rewritten(command, self.workspace)
        assert result is not None
        words, environment = result
        self.assertEqual(
            words,
            [
                "run",
                "--output-lock-file",
                str(self.workspace / "flake.lock"),
                f"REF#formatter.{albedo_nix.system()}",
                "--impure",
                "--",
                "src",
            ],
        )
        self.assertEqual(environment, {"PRJ_ROOT": str(self.workspace)})

    def test_committing_a_lock_into_the_main_checkout_is_refused(self):
        with self.assertRaises(albedo_nix.NixError):
            self.rewrite("flake lock --commit-lock-file")

    def test_unknown_commands_and_flags_go_to_nix_to_refuse(self):
        for line in ["frobnicate .", "build --frobnicate"]:
            with self.subTest(line), self.assertRaises(albedo_nix.Unreadable):
                self.read(line)


class CommandNamesTest(unittest.TestCase):
    def test_an_advertised_name_takes_priority_over_its_alias(self):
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
            with self.subTest(words):
                self.assertEqual(albedo_nix.read(words, table).path, words)

    def test_known_aliases_work_when_only_the_alternate_paths_are_advertised(self):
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
        self.assertEqual(profile.path, ["profile", "add"])
        for name, path in [("shell", ["env", "shell"]), ("dev-shell", ["develop"])]:
            with self.subTest(name):
                command = albedo_nix.read([name, ".#x", "-c", "echo", "--flag"], table)
                self.assertEqual(command.path, path)
                self.assertEqual(command.program, ["echo", "--flag"])


class ShimProcessTest(unittest.TestCase):
    def test_two_homes_shims_reach_the_real_nix(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            first, second, real = (
                root / name / "shims" / "nix" for name in ("first", "second", "real")
            )
            for directory in (first, second):
                directory.mkdir(parents=True)
                (directory / "nix").write_text(albedo_shims.NIX)
                (directory / "nix").chmod(0o755)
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
                    [str(first), str(second), str(real), os.environ.get("PATH", "")]
                ),
                "ALBEDO_HOME": str(root / "home"),
                "ALBEDO_SHIMS_PYTHON": str(launcher),
                "ALBEDO_SHIMS_LIB": str(Path(albedo_nix.__file__).parent),
            }
            result = subprocess.run(
                [str(first / "nix"), "--version"],
                env=environment,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("REAL-NIX --version", result.stdout)
            self.assertEqual(launches.read_text(), "x")

    def test_a_timed_out_helper_does_not_leave_its_child_running(self):
        with tempfile.TemporaryDirectory() as temporary:
            pidfile = Path(temporary) / "pids"
            script = (
                "import os,subprocess,sys,time; from pathlib import Path; "
                "child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); "
                f"Path({str(pidfile)!r}).write_text(str(os.getpid())+' '+str(child.pid)); "
                "time.sleep(60)"
            )
            try:
                with mock.patch.object(albedo_nix, "STEP_TIMEOUT", 0.5):
                    with self.assertRaises(albedo_nix.NixError):
                        albedo_nix._step(
                            [sys.executable, "-c", script], None, "test helper"
                        )
                parent, child = map(int, pidfile.read_text().split())
                for pid in (parent, child):
                    status = subprocess.run(
                        ["ps", "-o", "stat=", "-p", str(pid)],
                        capture_output=True,
                        text=True,
                        timeout=5,
                    ).stdout.strip()
                    # Gone, a zombie, or (macOS `E`) killed and still being torn down.
                    ended = not status or status.startswith("Z") or "E" in status
                    self.assertTrue(ended, (pid, status))
            finally:
                if pidfile.exists():
                    for pid in map(int, pidfile.read_text().split()):
                        try:
                            os.kill(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass


class ExportTest(unittest.TestCase):
    def test_exports_are_the_scripts_own(self):
        script = (
            'nix_saved_PATH="$PATH"\n'
            "PATH=''\n"
            "export PATH\n"
            "CC='clang'\n"
            "export CC\n"
            "HOME='/homeless-shelter'\n"  # assigned, not exported: the caller keeps theirs
            "declare -a outputs=('out')\n"
            "f ()\n"
            "{\n"
            '    export SOURCE_DATE_EPOCH="$time";\n'  # a function body: does not run
            "}\n"
            'export NIX_LDFLAGS${role_post}+=" -L$1/lib";\n'
            'export NIX_BUILD_TOP="$(mktemp -d)"\n'
        )
        self.assertEqual(albedo_nix.exported(script), {"CC", "NIX_BUILD_TOP"})


class DeltaTest(unittest.TestCase):
    def test_a_matching_value_is_kept_only_when_the_shell_provides_it(self):
        change = albedo_nix.delta(
            {"CGO_ENABLED": "1", "TERM": "xterm"},
            {"CGO_ENABLED": "1", "TERM": "xterm"},
            frozenset({"CGO_ENABLED"}),
        )
        self.assertEqual(change["set"], {"CGO_ENABLED": "1"})


class CaptureTest(unittest.TestCase):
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

    def test_a_capture_inside_the_shell_still_carries_its_exports(self):
        with tempfile.TemporaryDirectory() as scratch:
            fake = Path(scratch, "nix")
            fake.write_text(self.FAKE + self.SCRIPT + "RC\n")
            fake.chmod(0o755)
            with mock.patch.dict(os.environ, {"CGO_ENABLED": "1"}):
                change = albedo_nix.capture(
                    str(fake), ["installable"], Path(scratch, "profile"), Path(scratch)
                )
            self.assertEqual(change["set"]["CGO_ENABLED"], "1")
            self.assertEqual(change["set"]["CGO_LDFLAGS"], "-L/shell/lib")
            self.assertEqual(change["set"]["HOOKED"], "from-hook")
            self.assertNotIn("HOME", change["set"])
            self.assertEqual(change["prepend"]["PATH"], "/shell/bin")


class SelfExclusionTest(unittest.TestCase):
    """A shim that does not recognise its own directory on PATH runs itself
    forever. A symlinked home spells that directory two ways: PATH names
    /home/me/... while the shim runs from /local/home/me/..., and every level
    started another Python process until the host ran out of memory."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name).resolve()
        real, alias = root / "local-home", root / "home"
        shims = real / ".albedo" / "shims" / "nix"
        shims.mkdir(parents=True)
        alias.symlink_to(real)
        self.shim = shims / "nix"
        self.shim.write_text(albedo_shims.NIX)
        self.shim.chmod(0o755)
        bin_ = root / "bin"
        bin_.mkdir()
        fake = bin_ / "nix"
        dump = json.dumps({"args": {"flags": {}, "commands": {}}})
        fake.write_text(
            f"#!{sys.executable}\n"
            "import sys\n"
            f"print({dump!r} if sys.argv[1:] == ['__dump-cli'] else 'REAL-NIX ' + ' '.join(sys.argv[1:]))\n"
        )
        fake.chmod(0o755)
        system = os.pathsep.join(
            d for d in ("/usr/bin", "/bin") if os.path.isdir(d)
        ) or os.environ.get("PATH", "")
        self.env = {
            "PATH": os.pathsep.join(
                [str(alias / ".albedo/shims/nix"), str(bin_), system]
            ),
            "HOME": str(alias),
            "ALBEDO_HOME": str(root / "albedo-home"),
            "ALBEDO_SHIMS_PYTHON": sys.executable,
            "ALBEDO_SHIMS_LIB": str(Path(albedo_nix.__file__).parent),
        }

    def run_shim(self, **extra: str) -> str:
        # its own session, so a shim that keeps starting itself is stopped whole
        process = subprocess.Popen(
            [str(self.shim), "--version"],
            env={**self.env, **extra},
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        try:
            output, _ = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            self.fail("the shim kept running itself instead of the next nix on PATH")
        return output

    def test_the_python_shim_skips_its_own_directory_under_another_name(self):
        self.assertIn("REAL-NIX --version", self.run_shim())


if __name__ == "__main__":
    unittest.main()
