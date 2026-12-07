"""Regressions for remote FallbackJob.text(), write timeout scaling,
and NixOS Python discovery."""

import asyncio
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch
from urllib.request import build_opener

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
import albedo_ssh  # noqa: E402
from albedo_plugins import remote  # noqa: E402
from albedo_plugins import run as local_run  # noqa: E402
from albedo_plugins.run import JobFailed  # noqa: E402

sys.path.insert(0, str(ROOT / "test"))
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
import scratch  # noqa: E402
from fixtures.uv_release.uv_release_support import UvRelease  # noqa: E402

scratch.claim("harness")


class FakeHostError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code, self.message = code, message


def make_fake_ssh(directory: Path, path_override: str | None = None) -> str:
    script = directory / "ssh"
    override = f"export PATH={path_override!r}\n" if path_override is not None else ""
    script.write_text(
        "#!/bin/sh\n"
        "while [ $# -gt 0 ]; do\n"
        '  case "$1" in\n'
        "    -*) shift 2 ;;\n"
        "    *) break ;;\n"
        "  esac\n"
        "done\n"
        "shift\n"
        f"{override}"
        'exec sh -c "$*"\n'
    )
    script.chmod(0o755)
    return str(script)


async def noop_host(_method: str, _args: object) -> dict[str, object]:
    return {}


class FallbackTextParityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.home = tempfile.mkdtemp(prefix="albedo-rf-home-")
        cls.workspace = Path(tempfile.mkdtemp(prefix="albedo-rf-ws-"))
        cls.ssh_dir = Path(tempfile.mkdtemp(prefix="albedo-rf-ssh-"))
        make_fake_ssh(cls.ssh_dir)
        cls.env = patch.dict(
            os.environ,
            {
                "HOME": cls.home,
                "PATH": str(cls.ssh_dir) + os.pathsep + os.environ["PATH"],
                "ALBEDO_HOME": os.path.join(cls.home, ".albedo"),
                "ALBEDO_SSH": "loopback",
                "SHELL": "/bin/sh",
            },
        )
        cls.env.start()
        cls.addClassCleanup(cls.env.stop)
        cls.opener = patch("urllib.request._opener", build_opener(UvRelease()))
        cls.opener.start()
        cls.addClassCleanup(cls.opener.stop)
        cls.loop = asyncio.new_event_loop()
        cls.addClassCleanup(cls.loop.close)
        from albedo_api import PythonApi
        from albedo_capture import Capture

        api = PythonApi(
            cls.loop,
            noop_host,
            FakeHostError,
            Capture,
            64 * 1024,
            lambda _event: None,
            lambda _close: None,
            lambda _cls: None,
            2,
            ["run", "files", "remote"],
        )
        remote.configured.clear()
        remote.connections.clear()
        local_run.setup(api)
        remote.setup(api)
        cls.fallback = cls.loop.run_until_complete(
            remote.Remote().connect(
                python=sys.executable, modules=["definitely-not-a-module"]
            )
        )
        assert cls.fallback.degraded is not None
        cls.addClassCleanup(lambda: cls.loop.run_until_complete(cls.fallback.close()))

    @settings(max_examples=hypothesis_profiles.cases(10))
    @given(
        st.sampled_from(
            [
                "plain\nlines\n",
                "\x1b[31mred\x1b[0m\nprogress 1\rprogress 2\n",
                "utf8 ümlaut\n",
                "",
            ]
        ),
        st.integers(0, 5),
        st.booleans(),
    )
    def test_fallback_text_matches_local_job_contract(
        self, payload: str, code: int, check: bool
    ) -> None:
        program = (
            "import sys; sys.stdout.write(sys.argv[1]); sys.stdout.flush(); "
            "sys.exit(int(sys.argv[2]))"
        )

        async def run_both() -> dict[str, tuple[Any, ...]]:
            results: dict[str, tuple[Any, ...]] = {}
            for kind, start in (
                ("local", local_run.run),
                ("fallback", self.fallback.run),
            ):
                job = start(sys.executable, "-c", program, payload, str(code))
                pending = job.text(check=check)
                sliced = job.text(check=check)[-6:]
                rep = repr(pending)
                try:
                    full = str(await pending)
                    part = str(await sliced)
                    results[kind] = ("ok", full, part, rep, job.exit_code)
                except JobFailed as error:
                    results[kind] = (
                        "failed",
                        error.exit_code,
                        error.output,
                        type(error).__name__,
                        rep,
                    )
            return results

        seen = self.loop.run_until_complete(run_both())
        self.assertEqual(seen["fallback"], seen["local"])

    def test_fallback_text_refuses_past_one_mib(self) -> None:
        job = self.fallback.run(
            sys.executable, "-c", "import sys; sys.stdout.write('a' * 1048577)"
        )

        async def check() -> None:
            with self.assertRaisesRegex(ValueError, "1048576|1 MiB"):
                await job.text()

        self.loop.run_until_complete(check())

    def test_fallback_text_handles_timeouts(self) -> None:
        async def check() -> None:
            timed = self.fallback.shell(
                "printf 'partial\\n'; sleep 5",
                timeout=0.3,
            )
            with self.assertRaises(JobFailed) as raised:
                await timed.text()
            self.assertIn("timed out", str(raised.exception))
            # The deadline must outlast the remote shell printing its first
            # line, which a busy machine stretches past any fixed wait: grow it
            # until the line arrived before the deadline did.
            text = ""
            for deadline in (0.3, 1, 3):
                unchecked = self.fallback.shell(
                    "printf 'partial\\n'; sleep 5",
                    timeout=deadline,
                )
                text = await unchecked.text(check=False)
                self.assertIn("deadline exceeded", text)
                if "partial" in text:
                    break
            self.assertIn("partial", text)

        self.loop.run_until_complete(check())


class WriteTimeoutScalingTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.home = tempfile.mkdtemp(prefix="albedo-wt-home-")
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        self.ssh_dir = Path(tempfile.mkdtemp(prefix="albedo-wt-ssh-"))
        self.addCleanup(shutil.rmtree, self.ssh_dir, ignore_errors=True)
        make_fake_ssh(self.ssh_dir)
        self.env = patch.dict(
            os.environ,
            {
                "HOME": self.home,
                "PATH": str(self.ssh_dir) + os.pathsep + os.environ["PATH"],
                "ALBEDO_HOME": os.path.join(self.home, ".albedo"),
                "SHELL": "/bin/sh",
            },
        )
        self.env.start()
        self.addCleanup(self.env.stop)

    @settings(max_examples=hypothesis_profiles.cases(20))
    @given(st.integers(0, 512 * 1024 * 1024))
    def test_transfer_timeout_is_bounded_and_scales_with_size(self, size: int) -> None:
        timeout = remote._transfer_timeout(size)
        self.assertGreaterEqual(timeout, remote.COMMAND_TIMEOUT)
        self.assertLessEqual(timeout, remote.INVOKE_TIMEOUT)
        if size <= 1024:
            self.assertLess(timeout, remote.COMMAND_TIMEOUT + 1.0)
        if size >= 32 * 1024 * 1024:
            self.assertGreater(timeout, remote.COMMAND_TIMEOUT)

    async def test_large_write_scales_timeout_and_small_commands_stay_bounded(
        self,
    ) -> None:
        recorded: list[tuple[str, float, int | None]] = []

        async def fake_ssh_run(
            target: str,
            script: str,
            *,
            timeout: float | None = None,  # noqa: ASYNC109
            stdin: bytes | None = None,
        ) -> tuple[int | None, bytes, str]:
            effective = (
                remote._transfer_timeout(len(stdin) if stdin is not None else 0)
                if timeout is None
                else timeout
            )
            recorded.append(
                (script, effective, len(stdin) if stdin is not None else None)
            )
            return 0, b"", ""

        conn = remote.RemoteConnection({"host": "loopback", "remote_cwd": self.home})
        with patch.object(remote, "ssh_run", fake_ssh_run):
            await conn.write("small.txt", b"hi")
            await conn.write("big.bundle", b"x" * (32 * 1024 * 1024))
            await conn.write("explicit.bundle", b"x" * (32 * 1024 * 1024), timeout=42)
            await conn.read("small.txt")

        self.assertGreaterEqual(recorded[0][1], remote.COMMAND_TIMEOUT)
        self.assertLess(recorded[0][1], remote.COMMAND_TIMEOUT + 1.0)
        self.assertGreater(recorded[1][1], remote.COMMAND_TIMEOUT)
        self.assertEqual(recorded[2][1], 42)
        self.assertEqual(recorded[3][1], remote.COMMAND_TIMEOUT)

    async def test_ssh_run_defaults_and_honors_short_timeout(self) -> None:
        code, stdout, _ = await remote.ssh_run("loopback", "printf ok")
        self.assertEqual((code, stdout), (0, b"ok"))
        with self.assertRaises(remote.RemoteTimeout):
            await remote.ssh_run("loopback", "sleep 2", timeout=0.1)


class NixosPythonDiscoveryTest(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="albedo-nixos-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.home = self.root / "home"
        self.home.mkdir()
        self.remote_bin = self.root / "remote-bin"
        self.remote_bin.mkdir()
        # Expose standard POSIX tools, but NO python3 on PATH.
        for tool in (
            "sh",
            "uname",
            "mkdir",
            "mktemp",
            "tar",
            "gzip",
            "chmod",
            "touch",
            "mv",
            "rm",
            "cat",
            "grep",
            "test",
            "true",
            "pwd",
            "getconf",
            "nproc",
        ):
            found = shutil.which(tool)
            if found:
                target = self.remote_bin / tool
                if not target.exists():
                    target.symlink_to(found)
        self.login_shell = self.root / "loginsh"
        self.login_shell.write_text(
            '#!/bin/sh\nif [ "$1" = -l ]; then shift; fi\nexec /bin/sh "$@"\n'
        )
        self.login_shell.chmod(0o755)
        self.ssh_dir = self.root / "ssh-bin"
        self.ssh_dir.mkdir()
        make_fake_ssh(self.ssh_dir, path_override=str(self.remote_bin))
        self.nixos_marker = self.root / "etc_NIXOS"
        self.nixos_marker.write_text("")
        self.os_release = self.root / "os-release"
        self.os_release.write_text("ID=nixos\n")
        self.nix_store = self.root / "nix-store"
        self.nix_store.mkdir()
        self.sys_py = self.root / "sw-bin-python3"
        self.prof_py = self.root / "prof-bin-python3"

    def _run_probe(self, **kwargs: Any) -> Any:
        with (
            patch.dict(
                os.environ,
                {
                    "HOME": str(self.home),
                    "PATH": str(self.ssh_dir) + os.pathsep + os.environ["PATH"],
                    "ALBEDO_HOME": str(self.home / ".albedo"),
                    "SHELL": str(self.login_shell),
                },
            ),
            patch("urllib.request._opener", build_opener(UvRelease())),
            patch.object(albedo_ssh, "NIXOS_MARKER", str(self.nixos_marker)),
            patch.object(albedo_ssh, "OS_RELEASE", str(self.os_release)),
            patch.object(albedo_ssh, "NIX_STORE_DIR", str(self.nix_store)),
            patch.object(albedo_ssh, "NIXOS_SYSTEM_PYTHON", str(self.sys_py)),
            patch.object(albedo_ssh, "NIX_PROFILE_PYTHON", str(self.prof_py)),
        ):
            return albedo_ssh.probe("loopback", **kwargs)

    def test_prefers_nix_store_python_on_nixos_without_uv_python_install(self) -> None:
        old_bin = self.nix_store / "aaaa-python3-3.9.18" / "bin"
        old_bin.mkdir(parents=True)
        (old_bin / "python3").write_text("#!/bin/sh\necho 3.9\n")
        (old_bin / "python3").chmod(0o755)
        good_bin = self.nix_store / "zzzz-python3-3.14.10" / "bin"
        good_bin.mkdir(parents=True)
        (good_bin / "python3").symlink_to(sys.executable)

        result = self._run_probe()
        self.assertEqual(result["state"], "ready", result)
        self.assertFalse((self.home / "installed").exists())

    def test_uses_nix_fallback_when_store_has_no_python(self) -> None:
        built = self.root / "nix-built-python"
        (built / "bin").mkdir(parents=True)
        (built / "bin" / "python3").symlink_to(sys.executable)
        nix_cmd = self.remote_bin / "nix"
        nix_cmd.write_text(f"#!/bin/sh\necho {str(built)!r}\n")
        nix_cmd.chmod(0o755)

        result = self._run_probe()
        self.assertEqual(result["state"], "ready", result)
        self.assertFalse((self.home / "installed").exists())

    def test_prefers_system_python_path_before_nix_store(self) -> None:
        Path(self.sys_py).symlink_to(sys.executable)

        result = self._run_probe()
        self.assertEqual(result["state"], "ready", result)
        self.assertFalse((self.home / "installed").exists())

    def test_non_nixos_old_python_still_uses_uv_fallback(self) -> None:
        self.nixos_marker.unlink()
        self.os_release.write_text("ID=ubuntu\n")
        old_py = self.remote_bin / "python3"
        old_py.write_text("#!/bin/sh\necho 3.9\n")
        old_py.chmod(0o755)

        result = self._run_probe()
        self.assertEqual(result["state"], "ready", result)
        self.assertTrue((self.home / "installed").exists())

    def test_explicit_missing_candidate_does_not_fall_back_to_nix_store(self) -> None:
        good_bin = self.nix_store / "zzzz-python3-3.14.10" / "bin"
        good_bin.mkdir(parents=True)
        (good_bin / "python3").symlink_to(sys.executable)

        result = self._run_probe(candidate="./no-such-python")
        self.assertEqual(result["state"], "unsupported", result)
        self.assertIn("requested remote Python", str(result["detail"]))


if __name__ == "__main__":
    unittest.main()
