"""The bundle staged on a remote host holds the python sources and nothing a
tool left in the tree: a cache directory would travel to every host, and
shipping it changed what the host runs from."""

import io
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path
from unittest import mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_bundle
import albedo_shell
import albedo_ssh


def test_read_only_source_directories_can_be_staged() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch) / "bundle"
        plugins = root / "plugins"
        plugins.mkdir(parents=True)
        (plugins / "example.py").write_text("x")
        for directory in (root, plugins):
            directory.chmod(0o555)
        try:
            with mock.patch.object(albedo_bundle, "ROOT", root):
                data = albedo_ssh.archive()
        finally:
            for directory in (root, plugins):
                directory.chmod(0o755)
        destination = Path(scratch) / "remote" / "digest"
        subprocess.run(  # noqa: S603
            ["sh", "-c", albedo_ssh.stage_script(str(destination))],  # noqa: S607
            input=data,
            check=True,
        )
        assert (destination / "plugins/example.py").read_text() == "x"
        assert (destination / "plugins").stat().st_mode & 0o200


def test_sources_travel_and_caches_do_not() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        for name in (
            "a.py",
            "plugins/b.py",
            "plugins/__pycache__/b.cpython-314.pyc",
            ".ruff_cache/0.16.10/entry",
            "plugins/.mypy_cache/meta.json",
        ):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x")
        with mock.patch.object(albedo_bundle, "ROOT", root):
            data = albedo_ssh.archive()
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        names = {name.removeprefix("./") for name in archive.getnames()}
    assert {name for name in names if not name.endswith(("plugins", "."))} == {
        "a.py",
        "plugins/b.py",
    }


def test_shell_template_quotes_arguments_and_rejects_unknown_specs() -> None:
    target = Path("/tmp/a b; rm -rf x")
    argv = ["git", "-C", target, "diff"]
    fragment = "&& echo ok"
    rendered = albedo_shell.sh(t"{argv} > {target} {fragment:raw}")
    assert rendered == (
        "git -C '/tmp/a b; rm -rf x' diff > '/tmp/a b; rm -rf x' && echo ok"
    )
    with pytest.raises(ValueError, match="unsupported shell template spec"):
        albedo_shell.sh(t"echo {target:unknown}")
