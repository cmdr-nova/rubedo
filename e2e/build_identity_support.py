"""Rebuild one library in a private runtime output owned by the lifecycle harness."""

import shlex
import subprocess
from pathlib import Path

from harness import ROOT, Albedo


class PackageBuild:
    def __init__(self, app: Albedo) -> None:
        self.output = app.root / "runtime"
        source = Path(app.env["ALBEDO_DAEMON"]).parent
        for package in source.iterdir():
            if (package / "ebin").is_dir():
                target = self.output / package.name
                target.mkdir(parents=True)
                for tree in ("ebin", "priv"):
                    if (package / tree).is_dir():
                        (package / tree).copy(target / tree, preserve_metadata=True)
        self.package = app.root / "albedo_bytes"
        self.package.mkdir()
        (ROOT / "packages/albedo_bytes/src").copy(
            self.package / "src", preserve_metadata=True
        )
        (ROOT / "packages/albedo_bytes/gleam.toml").copy_into(
            self.package, preserve_metadata=True
        )
        self.rebuild("before")
        # A recognized packaged layout runs the same private output. The
        # harness owns the daemon and cleanup, including any upgraded process.
        launcher = app.root / "bin/albedo-daemon"
        launcher.parent.mkdir()
        library = app.root / "lib"
        library.mkdir()
        (library / "albedo").symlink_to(self.output)
        launcher.write_text(
            "#!/bin/sh\nexec "
            + shlex.quote(str(ROOT / "apps/albedo/priv/bin/albedo-daemon"))
            + " erl -pa "
            + shlex.quote(str(self.output))
            + "/*/ebin -eval 'albedo@@main:run(albedo)' -noshell -extra \"$@\"\n"
        )
        launcher.chmod(0o755)
        app.env.update(
            ALBEDO_DAEMON=str(launcher), ALBEDO_STANDBY="0", ALBEDO_INSPECT="1"
        )
        app.env.pop("ALBEDO_PRELOAD", None)

    def rebuild(self, value: str) -> None:
        (self.package / "src/albedo_bytes/build_probe.gleam").write_text(
            f'pub fn value() -> String {{ "{value}" }}\n'
        )
        subprocess.run(  # noqa: S603
            [  # noqa: S607
                "gleam",
                "compile-package",
                "--target",
                "erlang",
                "--no-dev",
                "--package",
                str(self.package),
                "--out",
                str(self.output / "albedo_bytes"),
                "--lib",
                str(ROOT / "apps/albedo/build/dev/erlang"),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
