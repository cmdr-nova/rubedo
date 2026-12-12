"""Where the job PATH finds nix when the daemon started with a thin one: a GUI
or launchd start never ran the user's profile, so nix was missing from every
job and its shim was never put in front of it."""

import contextlib
import os
import sys
import tempfile
from pathlib import Path
from typing import Self
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
from albedo_plugins.nix.plugin import NIX
from albedo_plugins.run_shims import Shim, prepend


class Fallbacks:
    """A private ALBEDO_HOME and nix fallbacks under a scratch root."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            scratch = tempfile.TemporaryDirectory()
            self.stack.callback(scratch.cleanup)
            self.root = Path(scratch.name).resolve()
            self.stack.enter_context(
                mock.patch.dict(os.environ, ALBEDO_HOME=str(self.root / "home"))
            )
            self.thin = self.root / "thin"
            self.thin.mkdir()
            self.profile = self.root / "profile"
            self.profile.mkdir()
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def program(self, directory: Path, name: str = "nix") -> None:
        (directory / name).write_text("#!/bin/sh\n")
        (directory / name).chmod(0o755)

    def entries(self, path: Path, *profiles: Path) -> list[str]:
        fallbacks = profiles or (self.root / "missing", self.profile)
        shim = Shim(
            needs="nix", name="nix", script=NIX, fallbacks=tuple(map(str, fallbacks))
        )
        environment = prepend({"PATH": str(path)}, [shim])
        assert environment is not None
        return environment["PATH"].split(os.pathsep)


def test_a_missing_nix_is_found_in_the_first_directory_that_holds_it() -> None:
    with Fallbacks() as case:
        case.program(case.profile)
        entries = case.entries(case.thin)
        assert entries[1:] == [str(case.thin), str(case.profile)]
        assert Path(entries[0]).parent.name == "shims"


def test_the_fallback_never_shadows_a_nix_the_user_put_on_path() -> None:
    with Fallbacks() as case:
        case.program(case.profile)
        users = case.root / "users"
        users.mkdir()
        case.program(users)
        entries = case.entries(users)
        assert entries[1:] == [str(users)]


def test_nothing_is_added_where_no_directory_holds_nix() -> None:
    with Fallbacks() as case:
        assert case.entries(case.thin) == [str(case.thin)]


def test_a_directory_without_an_executable_nix_is_not_added() -> None:
    with Fallbacks() as case:
        (case.profile / "nix").write_text("not executable")
        assert case.entries(case.thin) == [str(case.thin)]


def test_only_the_directory_that_holds_nix_joins_path() -> None:
    with Fallbacks() as case:
        other = case.root / "other"
        other.mkdir()
        case.program(other, "unrelated")
        case.program(case.profile)
        entries = case.entries(case.thin, other, case.profile)
        assert str(other) not in entries
        assert str(case.profile) in entries
