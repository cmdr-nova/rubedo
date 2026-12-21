# Install

> **Rubedo:** the commands on this page install upstream Albedo, not Rubedo. To
> install Rubedo, see the Rubedo section of the [README](../README.md).

Albedo is pre-alpha and runs on Linux and macOS. The Nix package includes the
daemon, the clients, Python for the kernel, and headless Chrome for the agent's
browser tools.

## With Nix

Try it without installing anything:

```sh
nix run git+https://tangled.org/okami.mom/albedo
```

Install it into your profile:

```sh
nix profile install git+https://tangled.org/okami.mom/albedo
albedo
```

The package installs `albedo` and four supporting commands:

- `albedo-tui` opens the terminal client.
- `albedo-web` serves the web client.
- `albedo-acp` speaks ACP over stdio.
- `albedo-server` runs the daemon in the foreground.

To declare Albedo in your configuration and run its daemon as a login service,
see [Manage Albedo with home-manager](home-manager.md).

### Use the binary cache

When you run the Albedo flake directly, Nix may ask whether to trust
`https://albedo.cachix.org`, `https://tg.cachix.org`, and their signing keys.
Nix can download matching builds from either cache, including the Tangled CLI
(`tg`) for the development shell. To accept the flake settings for a single run,
use `nix run --accept-flake-config git+https://tangled.org/okami.mom/albedo`.
Nix builds missing packages locally.

If you use Albedo as an input to your own flake, configure the caches on the
machine that builds it. On NixOS or nix-darwin, add these settings to your
system configuration and rebuild:

```nix
nix.settings = {
  extra-substituters = [ "https://albedo.cachix.org" "https://tg.cachix.org" ];
  extra-trusted-public-keys = [
    "albedo.cachix.org-1:IS9j0mxv++EvWfedcgFRTQFBUBL+H/ahWy0LzK67qJ0="
    "tg.cachix.org-1:e2ux5xNOJcVN2s4iA0+Q1Ptc50scVTx63EDRr8S6B+Q="
  ];
};
```

On other multi-user Nix installations, add these lines to `/etc/nix/nix.conf`
and restart the Nix daemon:

```ini
extra-substituters = https://albedo.cachix.org https://tg.cachix.org
extra-trusted-public-keys = albedo.cachix.org-1:IS9j0mxv++EvWfedcgFRTQFBUBL+H/ahWy0LzK67qJ0= tg.cachix.org-1:e2ux5xNOJcVN2s4iA0+Q1Ptc50scVTx63EDRr8S6B+Q=
```

## Without Nix

The deb, rpm, and Arch packages install `albedo-web`, `albedo-acp`,
`albedo-server`, and `albedo-tui` under `/usr/bin`. Before upgrading, move any
private wrappers you placed at those paths into `~/.local/bin`. Arch refuses the
conflicting files. Debian and RPM upgrades can replace them.

To build from a checkout, you need:

- [Gleam](https://gleam.run) 1.19 or newer, with Erlang/OTP 29
- [Go](https://go.dev) 1.27.3 or newer
- Python 3.15 or newer and `uv`
- Rust 1.96 or newer and Cargo
- Node.js to build the [web client](web.md)

```sh
git clone https://tangled.org/okami.mom/albedo
cd albedo
uv sync --locked --project python
(cd apps/albedo && gleam build)
cargo build --locked --release --manifest-path native/iroh/Cargo.toml --target-dir native/iroh/target
go -C cli install -ldflags "-X main.buildRoot=$(pwd)" ./cmd/albedo...
albedo
```

`go install` puts all five commands in `~/go/bin` by default. Keep them together
and put that directory on your `PATH`. The `-ldflags` argument tells the client
where the checkout is, because the daemon runs from that checkout. Keep the
checkout in place and keep `gleam` on your `PATH`. If you move the checkout, set
`ALBEDO_ROOT` to its new path.

When you update from a checkout:

- If your update script builds only `./cmd/albedo`, change it to
  `./cmd/albedo...` before upgrading.
- Run the Cargo build again each time you update Albedo.
- When an update changes `python/pyproject.toml` or `python/uv.lock`, run
  `uv sync --locked --project python` again.
- If you use the web client, rebuild it and restart the gateway after an update.
  See [Updating the web client](web.md#updating).

After you install, run [`albedo pair`](web.md#pair-a-browser-on-another-device)
to pair a browser on another device with this computer.

## First run

```sh
albedo login   # add a model provider
albedo         # open the terminal client in the current folder
```

`albedo` starts the daemon when none is running, and the daemon keeps your
agents working after you close the client. `albedo daemon --stop` stops it. See
[Daemon attachment and local startup](daemon-lifecycle.md) for how the client
finds, starts, and replaces a daemon.

From here, open the [web client](web.md), or run `albedo --help` for the rest of
the commands.

## Optional: code review images

The `view` extension lets an agent review their own changes as highlighted
images. It is part of the Nix package. From a checkout, it needs `cargo`:

```sh
native/render/install.sh   # then enable view in /extensions
```
