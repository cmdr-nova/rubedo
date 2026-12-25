# Release

[The release workflow](../.tangled/workflows/release.yml) builds Linux x86_64
artifacts for `v*` tags and manual runs. It smoke-tests the artifacts and
uploads only tag builds.

## What is built

[release/build.sh](../release/build.sh) accepts an optional version, defaults to
`git describe`, and runs [inside.sh](../release/inside.sh) in an Ubuntu 22.04
container. Output goes to `build/release/<version>/`. The script selects Podman
or Docker and uses `ALBEDO_RELEASE_CACHE` for its cache when set.

### Bundled runtimes and pairing

The build bundles these components into the shipment:

- The locked [kernel project](../python/pyproject.toml), whose dependencies are
  installed into the bundled CPython before sealing the shipment.
- The [Photon transport](../extensions/photon/README.md), packaged with its
  private [Python dependency group](../python/pyproject.toml).
- `albedo-iroh`, built for musl and installed beside the daemon launcher. Read
  [Pairing process](../docs/daemon-lifecycle.md#pairing-process) for what the
  process does.

Before the web build, the release build compiles the browser bindings with
[`build-web.sh`](../native/iroh/build-web.sh). That script uses the
`wasm32-unknown-unknown` target from the same Rust toolchain, along with clang
and `llvm-ar` from the container, and installs `wasm-bindgen-cli` with
`cargo install` at the `wasm-bindgen` version in the crate's `Cargo.lock`.

The web build then runs with `ALBEDO_IROH_WEB` set. In that mode,
[Vite](../web/vite.config.ts) fails when the bindings are missing instead of
falling back to the stub that cannot pair. The build also checks that the
pairing WebAssembly reaches the shipment's `web/assets` directory.

### Package formats and web service restarts

The build produces an AppImage along with deb, rpm, and Arch packages.
[The package launcher](../release/packages/albedo) supplies daemon and web
paths, [AppRun](../release/appimage/AppRun) sets up the AppImage environment,
and the [daemon launcher](../release/albedo-daemon) runs the bundled shipment.

The deb, rpm, and Arch packages run
[restart-web.sh](../release/packages/restart-web.sh) after install and upgrade
(deb `postinst`, rpm `%post`, and Arch `post_install` and `post_upgrade`). For
each user with a running user service manager, the script lists active
`albedo-web.service` and `systems.albedo.web-*.service` units and reads the
program each loaded definition starts. It reads `ExecStart` as JSON through
`busctl --user --json=short` because `systemctl show` prints it as text that
does not quote a path containing `;`. That lookup requires systemd 240 or later
and the user's session bus, so the script skips any manager without them and any
unit whose definition starts more than one command.

The script runs `systemctl --user try-restart` only on units whose program is
one of this package's executables, so service gateways run the new `albedo-web`.
Those executables are the `/usr/bin` launchers, `/usr/lib/albedo/bin/albedo`,
and `albedo-web` from [nfpm.yaml](../release/packages/nfpm.yaml).
[`LoadedStartsThisInstallation`](../cli/internal/platform/loginservice/web.go)
applies the same rule in the CLI by reading the loaded `ExecStart` through
`busctl`. When `busctl` cannot respond for a loaded unit, the CLI does not
restart it. The CLI skips the `busctl` read only when `systemctl show` reports
`LoadState` as `not-found` or `stub`, because starting the unit then reads the
unit file. Any other `LoadState`, or a missing state, blocks the restart.

A Home Manager unit runs its own Nix store path, and Home Manager restarts it on
a switch. The hook skips Home Manager units, units from another installation,
and any unit whose program it cannot read. It ignores every failure so a package
transaction never fails because of it.
[`restart_web_test.py`](../test/harness/daemon/restart_web_test.py) tests the
script against a fake `systemctl`. Detached gateways and the AppImage have no
hook, so the next `albedo web` replaces a gateway from another build. See
[web gateway](web.md#server-and-authentication).

## Nix packages

[The daemon module](../apps/albedo/package.nix) selects its explicit
[shipment builder](../apps/albedo/shipment.nix). It materializes the top-level
Python tree and selects the interpreter built by [uv2nix](../python/package.nix)
from the [kernel lockfile](../python/uv.lock). It installs renderer and usage
helpers, sets the private Photon dependency directory, includes `albedo-iroh`
under `libexec/albedo`, and seals the shipment after fixup. The
[Home Manager](../nix/home-manager/module.nix) web unit and agent run
`albedo-web` by store path, so switching to another package changes the unit and
triggers an activation restart of the gateway.

[The lint module](../tools/lint/package.nix) selects its own executable
shipment. [The client package](../nix/packages/tui.nix) builds the Go
executables with `gomod2nix` from [cli/gomod2nix.toml](../cli/gomod2nix.toml).
The public `default`, `albedo`, `albedo-server`, `daemon`, client, and web
outputs retain their names, and [default.nix](../default.nix) exposes the same
flake outputs through flake-compat.

[The Nix workflow](../.tangled/workflows/nix.yml) evaluates every system and the
compatibility entrypoint, runs package checks, and builds Albedo, the Linux
desktop app (`albedo-desktop`), lint, and representative production libraries.
It also builds the web client as a static site. See
[workspace Nix builds](workspace-packages.md#nix) for shared package ownership
and source selection.

## Testing

[release/smoke.sh](../release/smoke.sh) installs an artifact in a container and
verifies the installed build:

- runs the CLI, starts a daemon, and lists sessions
- confirms that the packaged Python can serialize and restore a function with
  `dill`
- loads the packaged Photon helper and Python dependencies without connecting to
  a server
- lists paired browsers
- runs the bundled `albedo-iroh` on its usage path without enabling pairing
- confirms that the shipped web client contains the pairing WebAssembly
- stops the daemon after the checks finish

When adding a native kernel dependency, exercise it from the installed artifact
so missing shared libraries fail the smoke test. The workflow names the
container images used for each format. See [testing](testing.md) for general
test execution.

## Storage

[release/upload.sh](../release/upload.sh) uploads artifacts and checksums for
the tag. The workflow skips that step for manual runs. Bucket policy and
deployed infrastructure are outside this repository's evidence.

## Opt-in GitHub companion release manifests

[GitHub CI](../.github/workflows/ci.yml) can export the tested Linux and Apple
silicon Nix closures on pushes to main when the repository variable
`DAEMON_RELEASE_ENABLED` is `1`. Existing PR and manual companion artifact
exports are unchanged and cannot publish a deployable manifest. The final
`release-manifest` job depends on the hygiene checks, all test suites and both
package jobs. It signs a bounded JSON manifest containing the exact repository,
source revision, run ID, run attempt, platform, artifact ID and artifact digest
with the separate `DAEMON_RELEASE_SIGNING_KEY` secret in the `daemon-release`
environment. Missing signing configuration publishes no signed manifest. The
signer job does not check out or execute candidate code.

Hosted Linux and Apple silicon packages use the checkout SHA, run ID and attempt
as Nix inputs to the renderer, usage tool and web client. The daemon seals those
renderer and usage paths before the package wraps it. This separates retries and
local builds even when toolchains embed temporary paths in the outputs. It does
not guarantee byte reproducibility. Compare the complete closure against
existing store contents before importing. Stop on any conflicting path. Local
`nix build .#albedo` keeps its usual inputs.

The external owner-managed release controller verifies the complete main-push CI
run, pinned signing public key, manifest and downloaded artifact digest. This
workflow does not deploy packages, access private daemon state or provision host
credentials. Local profile and channel cutover, health checks and rollback
require a separately tested host adapter. Leave release production disabled
until the owner provisions its distinct signing key and reviews the first
artifact. Enabling both package builds increases CI time and storage.

For the initial signed artifact, provision the signing key in the protected
environment and enable the repository variable before a reviewed main-branch
push. A manually dispatched workflow or PR run cannot create the deployment
manifest. Check that both package jobs and the final manifest job succeed on
that exact main revision. A successful workflow with skipped signing is not a
signed release.

Verify the downloaded closure ZIP and the inner `SHA256SUMS`, platform,
`source-revision`, `store-path` and `closure.paths` before any Nix import. Use a
disposable profile and private daemon home for the first import and smoke test.
Keep the existing profile generation available for rollback. The release
controller's observation mode must not restart the live daemon or channels. Do
not enable promotion until the grid and macOS adapters have independently
demonstrated admission draining and rollback without restoring live databases.

## Optional Mac Nix cache

The [Mac package and release jobs](../.github/workflows/ci.yml) can publish a
separate file cache for an isolated Apple silicon guest. The six-file closure
ZIP, release manifest, observer and local fallback keep their existing
contracts. The additional compressed NARs cost roughly one more closure per
enabled release and expire with the index after 30 days.

1. On a trusted signing machine, provision a dedicated Nix signing key named
   `rubedo-mac-1`. Keep it separate from SSH keys. Store the private key only as
   `RUBEDO_MACOS_NIX_SIGNING_KEY` in the protected `daemon-release` environment.
   Set repository variable `RUBEDO_MACOS_NIX_PUBLIC_KEY` to the corresponding
   public key and independently pin it for the isolated guest. Keep the host and
   build account trust settings unchanged.
2. After review, set repository variable `RUBEDO_MACOS_NIX_CACHE` to `1` for
   future main pushes with `DAEMON_RELEASE_ENABLED=1`. Keep it unset to omit
   cache publication. The Mac builder exports the same root and checks path
   membership. It uploads compressed data and sends a bounded index to the
   protected signer. The signer checks graph closure and key identity, signs the
   index with Nix and verifies its signatures. It has no package bytes. Missing
   keys, malformed metadata or signing failures block publication when enabled.
   The [fixture test](../test/checks/mac-cache.sh) uses temporary keys and a
   disposable store.
3. Require the complete successful main push and independently verified release
   ZIP above. Obtain `rubedo-mac-index-<run>-<attempt>` and
   `rubedo-mac-nars-<run>-<attempt>` from that exact attempt. Verify artifact
   identities, expiration and ZIP digests against GitHub before processing.
   Reject unsafe names, links, duplicates, unexpected files or oversized input.
4. Verify `cache.json.sig` over `cache.json` with the pinned release signer,
   identity `daemon-release` and namespace `daemon-release-macos-cache-v1`.
   Require version 1, the SHA-256 of the verified `release.json`, the
   independently pinned Nix public key, the data artifact ID and ZIP SHA-256,
   and the SHA-256 of the index's `SHA256SUMS`. Require exact checksum coverage
   of `store-path`, `cache/nix-cache-info` and every `.narinfo`. Check each file
   before using the index.
5. In a private staging directory, place the data artifact's `nar/` under
   `cache/`. Compare the root, complete path set, references, NAR sizes and
   hashes against the authenticated legacy export. Verify the entire file cache
   with
   [Nix store verify](https://nix.dev/manual/nix/2.35/command-ref/new-cli/nix3-store-verify.html)
   using the independent pin, recursive content checks and at least one matching
   signature per path. Stop on any mismatch or pre-existing store conflict. The
   cache conveys no permission to import, switch or restart. The current
   observer does not consume these extra artifacts.

## Local Apple-silicon source authorization

For the separately managed MacBook Update Agent, a protected main-push job may
sign a source-only authorization in namespace `daemon-release-macos-source-v1`
after the hygiene, change detection, all Linux tests and Linux packaging
succeed. It pins the commit, CI run/attempt and Linux artifact metadata. This is
**not** a release manifest and does not change the normal two-platform signed
release gate. The independent host controller checks the completed exact main
run and permits a native build only if the hosted macOS package was cancelled
before any steps ran and the normal manifest was skipped; actual or ambiguous
native failures block it. The host builds in an isolated non-admin account,
verifies the local closure and records a host-local receipt. No self-hosted
Actions runner, signing secret on the Mac, cross-host package authority or
automatic installation is authorized by this receipt. Native runtime promotion
and rollback require separate host-specific verification.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
