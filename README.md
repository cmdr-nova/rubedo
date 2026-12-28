# Rubedo

Rubedo is a fork of [Albedo](https://tangled.org/okami.mom/albedo) kept for
Shana, a long-term companion persona, rather than for coding. In alchemy, rubedo
is the red stage that comes after albedo. Everything below this section is
upstream's README and describes Albedo as its authors wrote it.

How Rubedo differs from upstream:

- **A persona's prompt leads.** When a session has an explicit main prompt, such
  as a persona's, the system prompt starts with that text. Upstream always puts
  its coding-agent line first and the persona under it. See
  [prompt context](robot-docs/context.md).
- **Longer tool docs are served on demand.** The MCP Events, channels, resources
  and server-skills instructions and the python tool's notes on cell repair,
  output paging, media limits and shell output (about 7,300 characters together)
  no longer ride in every prompt. The prompt names them, and `mcp.guide(topic)`
  or `cells.guide(topic)` in the kernel returns each text whole.
- **User-only commands are listed by name.** The model cannot run `/reload`,
  `/compact`, `/fast` and the other user-only commands, so its session-commands
  block names them on one line (so it can still suggest one) instead of
  describing each. `commands.catalog()` still describes every command in full.
- **Upstream arrives as a daily pull request.** Every morning (09:17 UTC),
  `.github/workflows/upstream-sync.yml` merges okami.mom's new Albedo commits
  into a copy of main on the `upstream-sync` branch, opens or refreshes a pull
  request for it and runs CI there. Upstream moves fast, so a small daily merge
  conflicts less than a weekly one. A conflicting merge shows up in the pull
  request to be resolved by hand, and a branch someone has added commits to is
  never overwritten.
- **Chat-only models.** A `model-facts.json` entry with
  `"chat": {"tools": false}` sends its model only the persona, memory notes and
  conversation, with no tool definitions or tool instructions, for small local
  models on a CPU. Such a session also writes no automatic title, so a turn is
  one model request. See
  [chat-only models](robot-docs/model-facts.md#chat-only-models).
- **Mac builds skip the Linux renderers.** On macOS, the Nix package leaves out
  the static `albedo-render` builds for remote Linux hosts, so installing never
  compiles Rust on the Mac. To render on a remote Linux host from a Mac, point
  `ALBEDO_RENDER_REMOTE` at a directory holding `linux-<arch>/albedo-render`.
  Linux builds are unchanged.
- **`rubedo` commands.** The package installs `rubedo`, `rubedo-tui`,
  `rubedo-web`, `rubedo-acp` and `rubedo-server` beside the `albedo` ones. Both
  names run the same programs, so `rubedo --persona shana` and
  `albedo --persona shana` do the same thing. The config directory (`~/.albedo`)
  and the `ALBEDO_*` environment variables keep upstream's names.
- **Mirroring.**
  [github.com/cmdr-nova/rubedo](https://github.com/cmdr-nova/rubedo) is the main
  repository. A GitHub Action mirrors `main` to
  [tangled.org/valerie.bsky.mkultra.monster/rubedo](https://tangled.org/valerie.bsky.mkultra.monster/rubedo).
  Changes from upstream come in through an `upstream` remote.
- **GitHub workflows.** `.github/workflows/` holds Rubedo's own CI (hygiene,
  unit suites and the package build) and the Tangled mirror. The
  `.tangled/workflows` pipelines are upstream's.

Each change to how Rubedo behaves gets listed here.

Install Rubedo from a checkout:

```sh
git clone git@github.com:cmdr-nova/rubedo.git
nix profile install --accept-flake-config "git+file://$PWD/rubedo"
```

Rubedo stays under upstream's license; see [License](#license).

# Overview (pre-alpha)

![albedo in a terminal](docs/screenshot.png)

![the web client's canvas showing chats, a review with notes tied to its lines, a terminal, and an artifact](docs/web-canvas.png)

![the web client tiled with three windows side by side](docs/web-tiling.png)

Albedo is a coding agent daemon written in Gleam on BEAM, with a Go terminal
client, a Svelte web client, and a Python execution kernel. Clients connect to
the daemon to create and control sessions. The kernel gives agents a persistent
Python workspace for running tools and working with data.

The Python REPL design is based on
[prime-agent](https://github.com/PrimeIntellect-ai/prime-agent/).

## Contributing

Read the [repository instructions](AGENTS.md) and
[Change Albedo](robot-docs/contributing.md) before making a change. Use the
[robot documentation index](robot-docs/README.md) to find subsystem owners,
contracts, and contribution guidance. The [documentation index](docs/readme.md)
links API contracts and operator guides.

## Build and install

Read the [install guide](docs/install.md) to install Albedo. To build the Go
clients on their own, run these commands.

```sh
# build native go cli
go -C cli build -o bin/ ./cmd/albedo...
./cli/bin/albedo

# or to install it globally
go -C cli install ./cmd/albedo...
albedo
```

If `albedo` is installed globally outside the checkout and needs to start the
daemon, set `ALBEDO_ROOT` to the absolute repo path:

```sh
ALBEDO_ROOT=/path/to/albedo albedo
```

Alternatively, embed the repo path at install time:

```sh
go -C cli install -ldflags "-X main.buildRoot=$(pwd)" ./cmd/albedo...
```

The default Nix package includes the clients, the daemon, the Python runtime,
and Chrome Headless Shell for browser automation. The development shell also
includes the browser. To build and check the default Nix package, run:

```sh
nix build .#albedo
nix run . -- --help
nix-build -A default   # without flakes: the root default.nix goes through flake-compat
# package checks, with a local mock provider (no model credentials):
python3 test/manual/nix_package_smoke.py "$PWD/result/bin/albedo"
```

You can also build the client and server separately:

```sh
nix build .#albedo-client --out-link result-client
nix build .#albedo-server --out-link result-server
ALBEDO_DAEMON="$PWD/result-server/bin/albedo-daemon" ./result-client/bin/albedo
```

To build the daemon from a checkout, run both build steps:

```sh
(cd apps/albedo && gleam build)
cargo build --locked --release --manifest-path native/iroh/Cargo.toml --target-dir native/iroh/target
```

To install the client and declare a login user service with home-manager, import
`albedo.homeModules.default`. See
[Manage albedo with home-manager](docs/home-manager.md) for configuration and
migration steps.

If Cargo is installed, you can also build the optional `view` renderer so the
model can inspect its changes and code as highlighted images during a final
review pass:

```sh
native/render/install.sh   # then enable `view` in /extensions
```

## CLI usage

Run `albedo` to open the terminal interface, or use `--prompt` to print a reply:

```sh
albedo -p "Explain this project"
rubedo -p "A one-off conversation" --persona shana --ephemeral
albedo --prompt "Run the checks" --session SESSION_ID --timeout 10m
albedo resume SESSION_ID
albedo sessions --json
albedo sessions read SESSION_ID 3      # the newest 3 turns (default 1); --json for structure
albedo sessions send SESSION_ID "message"
```

You can shorten session IDs to any unique prefix. Run `albedo --help` or
`albedo COMMAND --help` for command options.

Run `albedo pair` to
[pair a browser on another device](docs/web.md#pair-a-browser-on-another-device)
with this computer.

To inspect disk usage without starting the daemon, run `albedo storage --json`
or `albedo storage --sessions`. Offline database inspection and cleanup use the
local daemon executable without starting its server. Set `ALBEDO_DAEMON` to a
packaged executable or `ALBEDO_ROOT` to a source checkout. These storage
commands do not require Python.

To clean up local files, stop the daemon first:

```sh
albedo daemon --stop
albedo storage prune --backups
```

Cleanup shows a preview and asks for confirmation. To permanently delete
sessions, use `albedo storage prune --session SESSION_ID`, repeating `--session`
for each full ID. Add `--yes` to skip confirmation in scripts.

## Editor usage

Configure your ACP editor to run `albedo acp`. Use an absolute executable path
if `albedo` is not on the editor's `PATH`.

The editor uses your existing provider configuration. If no provider is
configured, run `albedo login` in a terminal. Execution requires a local daemon
and workspace. File tools use saved files, and closing the editor leaves
accepted work running.

The [ACP reference](robot-docs/acp.md) covers model selection, sessions,
cancellation, and editor MCP servers.

## Web usage

The web client lives in `web/` and uses Svelte. It renders a canvas of chat
windows on a desktop and one chat at a time on a phone. Because the Nix package
includes the web client, `albedo web` works straight away:

```sh
nix run . -- web           # serves on 127.0.0.1:4317 and opens the browser
albedo web --port 0 --no-open
nix build .#albedo-web     # just the built client
```

If you are running from a checkout without Nix, build the web client once first:

```sh
npm --prefix web ci
npm --prefix web run build
```

`albedo web` finds or starts the daemon the same way the terminal client does,
without exposing the daemon's token. When accessed only from this computer, the
page opens without sign-in. When serving on a network, `albedo web` prints a
sign-in link that you should not share.

On a Tailscale-connected host, `albedo web` shares with the tailnet
automatically when you have not set explicit or saved networks. Saved networks
also apply on later launches. To serve on localhost only, run
`albedo web --local`:

```sh
albedo web --local                              # localhost only
albedo web --allow 10.0.0.0 --allow 100.64.0.0   # home LAN and tailnet
albedo web --allow 192.168.1.0/24 --save         # remember it for next time
albedo web --save                                # forget the saved networks
```

Each `--allow` network can be a CIDR range or an address whose trailing zeros
act as wildcards, such as `10.0.0.0` for `10.0.0.0/8`. `albedo web` listens on
this machine's addresses in those networks, prints a sign-in link for each
address, and refuses connections from other devices. It rejects a bare `0.0.0.0`
or `::`, so pass `0.0.0.0/0` or `::/0` to allow every client. To serve a client
built elsewhere, set `ALBEDO_WEB_DIST`.

In the web client, you can:

- Start new sessions by picking a folder, provider, model, and effort level.
- Chat live with images, `/` commands, and a model picker in the composer.
- Review a turn's changes on highlighted diffs.
- Attach notes to a message, window, or diff lines and send them back together
  as one message.

Press ⌘K for everything else.

To work on the client, run the Vite dev server against the running daemon:

```sh
npm --prefix web run dev   # http://localhost:5173, restart it after the daemon restarts
npm --prefix web run check # svelte-check
```

The dev server listens on the local network without sign-in so other devices on
your network can open it. Anyone who reaches it gets full control of the daemon,
so run it only on a network you trust. See
[the web reference](robot-docs/web.md) for how the client works.

## Formatting

```sh
nix fmt                         # treefmt: Nix, Gleam, Go, Python, and shell files
pre-commit install              # once per checkout; available in `nix develop`
pre-commit run --all-files       # format, lint Python, and type-check Python
test/quick.sh                   # every static check, without a hook
test/quick.sh hygiene           # one group: hygiene or compliance
gleam format apps/albedo/src apps/albedo/test           # fix Gleam formatting
ruff format python test e2e perf    # fix Python formatting
ruff check                      # lint Python
ty check                        # type-check the kernel, plugins, and tests
```

The commit hook formats staged files, runs the Python checks, and requires
`gleam` on `PATH`. Because `jj` runs no Git hooks, run `test/quick.sh` before
each commit when using `jj`.

## Tests

```sh
./test.sh               # static checks, then the suites a change touches
./test.sh --list        # every suite; ./test.sh gleam go runs only those
go -C cli test ./...    # native go cli tests
go -C cli vet ./...     # native go cli vet
(cd apps/albedo && gleam test) # daemon Gleam suite
```

`test/manual` holds opt-in checks that need a packaged binary or real
credentials.

## License

albedo is Copyright © 2026 okami.mom, ptr.pet and aly.codes, and the other
contributors in its git history, under the
[GNU Affero General Public License v3.0 only](LICENSE) with the Classpath
exception, so independent modules combined with albedo may carry their own
licenses. See [AUTHORS.md](AUTHORS.md) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
