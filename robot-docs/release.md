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
It packages the [Photon transport](photon.md) with Node and the dependencies
from its [npm lockfile](../tools/photon/package-lock.json). It builds the Rust
[hosted pairing companion](../docs/daemon-lifecycle.md#hosted-browser-companion)
for musl and installs it alongside the daemon launcher. It builds the web
client's pairing bindings with [build-web.sh](../native/iroh/build-web.sh)
before the web build. That script uses the `wasm32-unknown-unknown` target of
the same Rust toolchain, clang and `llvm-ar` from the container, and a
`wasm-bindgen-cli` installed with `cargo install` at the `wasm-bindgen` version
pinned in the crate's `Cargo.lock`. The web build runs with `ALBEDO_IROH_WEB`
set, so [Vite](../web/vite.config.ts) fails instead of falling back to the stub
that cannot pair, and the build checks that the pairing WebAssembly reached the
shipped `web/assets`.

The build produces an AppImage and deb, rpm, and Arch packages.
[The package launcher](../release/packages/albedo) supplies daemon and web
paths. [AppRun](../release/appimage/AppRun) supplies the AppImage environment.
The [daemon launcher](../release/albedo-daemon) runs the bundled shipment.

The deb, rpm, and Arch packages run
[restart-web.sh](../release/packages/restart-web.sh) after install and upgrade
(deb `postinst`, rpm `%post`, Arch `post_install` and `post_upgrade`). For each
user with a running user service manager, it runs `systemctl --user try-restart`
on `albedo-web.service` (Home Manager) and `systems.albedo.web-*.service`
(`albedo web install`), so service gateways run the new `albedo-web`. It ignores
every failure, so a package transaction never fails because of it. A detached
gateway and the AppImage have no hook. The next `albedo web` replaces a gateway
from another build. See [web gateway](web.md#server-and-authentication).

## Nix packages

[The daemon module](../apps/albedo/package.nix) selects its explicit
[shipment builder](../apps/albedo/shipment.nix). It materializes the top-level
Python tree and selects the interpreter built by [uv2nix](../python/package.nix)
from the [kernel lockfile](../python/uv.lock). It installs renderer and usage
helpers, adds the [Photon executable](../nix/packages/photon.nix) to the
daemon's search path, and seals the shipment after fixup. The shipment includes
the native pairing companion under `libexec/albedo`. The
[Home Manager](../nix/home-manager/module.nix) web unit and agent run
`albedo-web` by its store path, so a switch to another package changes them and
the activation restarts the gateway.
[The lint module](../tools/lint/package.nix) selects its own executable
shipment. The public `default`, `albedo`, `albedo-server`, `daemon`, client, and
web outputs retain their names. [default.nix](../default.nix) exposes the same
flake outputs through flake-compat.

[The Nix workflow](../.tangled/workflows/nix.yml) evaluates every system and the
compatibility entrypoint, runs package checks, and builds Albedo, lint, and
representative production libraries, plus the hosted static web client. Shared
package ownership and source selection are described in
[workspace Nix builds](workspace-packages.md#nix).

## Testing

[release/smoke.sh](../release/smoke.sh) installs an artifact in a container,
runs the CLI, starts a daemon, lists sessions, and checks that its packaged
Python can serialize and restore a function with `dill`. It loads the packaged
Photon helper and SDK without connecting to a server. It lists paired browsers
and runs the bundled companion's usage path without activating hosted access. It
checks that the shipped web client contains the pairing WebAssembly. When adding
a native kernel dependency, exercise it from the installed artifact so missing
shared libraries fail the smoke test. The script stops the daemon after the
checks. The workflow names the container images used for each format. General
test execution is covered in [testing](testing.md).

## Storage

[release/upload.sh](../release/upload.sh) uploads artifacts and checksums for
the tag. The workflow skips that step for manual runs. Bucket policy and
deployed infrastructure are outside this repository's evidence.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
