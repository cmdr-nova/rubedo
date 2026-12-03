# Release

[The release workflow](../.tangled/workflows/release.yml) builds Linux x86_64
artifacts for `v*` tags and manual runs. It smoke-tests the artifacts and
uploads only tag builds.

## What is built

[release/build.sh](../release/build.sh) accepts an optional version, defaults to
`git describe`, and runs [inside.sh](../release/inside.sh) in an Ubuntu 22.04
container. Output goes to `build/release/<version>/`. The script selects Podman
or Docker and uses `ALBEDO_RELEASE_CACHE` for its cache when set.

The build exports the locked [kernel project](../python/pyproject.toml) and
installs its dependencies into the bundled CPython before sealing the shipment.
It packages the [Photon transport](../extensions/photon/README.md) with Node and
the dependencies from its [npm lockfile](../tools/photon/package-lock.json). It
builds `albedo-iroh` for musl and installs that binary beside the daemon
launcher. Read [Pairing process](../docs/daemon-lifecycle.md#pairing-process)
for what the process does. Before the web build, the release build compiles the
browser bindings with [`build-web.sh`](../native/iroh/build-web.sh). That script
uses the `wasm32-unknown-unknown` target from the same Rust toolchain. It uses
clang and `llvm-ar` from the container. It installs `wasm-bindgen-cli` with
`cargo install` at the `wasm-bindgen` version in the crate's `Cargo.lock`. The
web build then runs with `ALBEDO_IROH_WEB` set. [Vite](../web/vite.config.ts)
fails in that mode when the bindings are missing. It cannot fall back to the
stub that cannot pair. The build also checks that the pairing WebAssembly
reached the shipment's `web/assets` directory.

The build produces an AppImage and deb, rpm, and Arch packages.
[The package launcher](../release/packages/albedo) supplies daemon and web
paths. [AppRun](../release/appimage/AppRun) supplies the AppImage environment.
The [daemon launcher](../release/albedo-daemon) runs the bundled shipment.

The deb, rpm, and Arch packages run
[restart-web.sh](../release/packages/restart-web.sh) after install and upgrade
(deb `postinst`, rpm `%post`, Arch `post_install` and `post_upgrade`). For each
user with a running user service manager, it lists the active
`albedo-web.service` and `systems.albedo.web-*.service` units and reads the
program each loaded definition starts. It reads the `ExecStart` property as JSON
through `busctl --user --json=short`, because `systemctl show` prints it as text
that does not quote a path containing `;`. That needs systemd 240 or later and
the user's session bus. A manager without them is skipped, and so is a unit
whose definition starts more than one command. It runs
`systemctl --user try-restart` only on units whose program is one of this
package's executables, so service gateways run the new `albedo-web`. Those are
the `/usr/bin` launchers and `/usr/lib/albedo/bin/albedo` and `albedo-web` from
[nfpm.yaml](../release/packages/nfpm.yaml). The same rule decides whether a
service starts this installation in
[`LoadedStartsThisInstallation`](../cli/internal/loginservice/web.go). The CLI
reads the loaded `ExecStart` through `busctl` in the same way. When `busctl`
cannot answer for a loaded unit, the CLI does not restart the unit. It skips the
`busctl` read only when `systemctl show` reports `LoadState` as `not-found` or
`stub`, since a start then reads the file. Any other state, or none, refuses the
restart. A Home Manager unit runs its own Nix store path, and Home Manager
restarts it on a switch. The hook leaves that unit, a unit from another
installation, and a unit whose program it cannot read alone. It ignores every
failure, so a package transaction never fails because of it.
[`restart_web_test.py`](../test/harness/restart_web_test.py) runs it against a
fake `systemctl`. A detached gateway and the AppImage have no hook. The next
`albedo web` replaces a gateway from another build. See
[web gateway](web.md#server-and-authentication).

## Nix packages

[The daemon module](../apps/albedo/package.nix) selects its explicit
[shipment builder](../apps/albedo/shipment.nix). It materializes the top-level
Python tree and selects the interpreter built by [uv2nix](../python/package.nix)
from the [kernel lockfile](../python/uv.lock). It installs renderer and usage
helpers, adds the [Photon executable](../nix/packages/photon.nix) to the
daemon's search path, and seals the shipment after fixup. The shipment includes
`albedo-iroh` under `libexec/albedo`. The
[Home Manager](../nix/home-manager/module.nix) web unit and agent run
`albedo-web` by store path. A switch to another package therefore changes the
unit, and the activation restarts the gateway.
[The lint module](../tools/lint/package.nix) selects its own executable
shipment. The public `default`, `albedo`, `albedo-server`, `daemon`, client, and
web outputs retain their names. [default.nix](../default.nix) exposes the same
flake outputs through flake-compat.

[The Nix workflow](../.tangled/workflows/nix.yml) evaluates every system and the
compatibility entrypoint, runs package checks, and builds Albedo, lint, and
representative production libraries. It also builds the web client as a static
site. Shared package ownership and source selection are described in
[workspace Nix builds](workspace-packages.md#nix).

## Testing

[release/smoke.sh](../release/smoke.sh) installs an artifact in a container,
runs the CLI, starts a daemon, lists sessions, and checks that its packaged
Python can serialize and restore a function with `dill`. It loads the packaged
Photon helper and SDK without connecting to a server. It lists paired browsers.
It runs the bundled `albedo-iroh` on its usage path, and it does not turn
pairing on. It checks that the shipped web client contains the pairing
WebAssembly. When adding a native kernel dependency, exercise it from the
installed artifact so missing shared libraries fail the smoke test. The script
stops the daemon after the checks. The workflow names the container images used
for each format. General test execution is covered in [testing](testing.md).

## Storage

[release/upload.sh](../release/upload.sh) uploads artifacts and checksums for
the tag. The workflow skips that step for manual runs. Bucket policy and
deployed infrastructure are outside this repository's evidence.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
