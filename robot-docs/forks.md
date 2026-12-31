# Forks

Albedo builds against forks of five libraries, for changes their upstreams do
not have. Each fork is a repository under
[tangled.org/albedo.sh](https://tangled.org/albedo.sh) whose `main` is
upstream's branch with our commits on top. Those commits carry the reasons and
the tests, so `git log upstream/<branch>..main` in a fork lists what it changes.
The glisten fork starts at upstream's v9.0.1 instead, because mist does not
compile against its unreleased branch: use `git log v9.0.1..main` there.

| Fork                                                     | What it adds                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [mist](https://tangled.org/albedo.sh/mist)               | Idle connections close, also before their first request. An event stream stops when its client disconnects, and keeps nothing of its request. Mist reads and writes WebSocket frames itself, so messages in several frames, compressed or empty ones arrive whole, one over 64 MiB is refused, and an invalid frame closes the connection. A request with an ambiguous length is refused. Handshakes, repeated header fields, `Connection: close` and file responses follow their RFCs. A slow disk cannot fail the boot. |
| [glisten](https://tangled.org/albedo.sh/glisten)         | A client that connects while the server starts is served. A failed accept or a connection that cannot start does not stop the listener.                                                                                                                                                                                                                                                                                                                                                                                   |
| [bubbletea](https://tangled.org/albedo.sh/bubbletea)     | The result of `tea.Exec` reaches the model before any later key. A frame taller than the screen keeps only its visible rows in memory.                                                                                                                                                                                                                                                                                                                                                                                    |
| [ultraviolet](https://tangled.org/albedo.sh/ultraviolet) | Cells share their styles and links, so a cell takes 40 bytes instead of 112.                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| [glamour](https://tangled.org/albedo.sh/glamour)         | `WithExtensions` and `WithElement` parse and render nodes of ours, such as math. The `HangBlocks` list style keeps everything in a list item under its text. `WithCodeFormatter` and the `glamour_minimal` build tag leave unused parts out of a program.                                                                                                                                                                                                                                                                 |

Prefer upstream. Fork a library only for a change albedo needs and upstream does
not have, and drop our commit once upstream solves the same problem as well.

## Change a fork

1. Clone the fork and add upstream as a remote.
2. To take upstream's changes, merge its branch into `main`. Resolve a conflict
   in favor of the better design, whichever side it is from. When upstream now
   covers one of our commits, revert ours.
3. Add a change of ours as its own commit, with a test that fails without it.
4. Run the fork's tests, then push `main` to Tangled.
5. [Point albedo at the new commit](#pin-a-commit) and run its tests.

The release build and the Nix package compile the client with the
`glamour_minimal` tag, which drops SVG images and Chroma's own formatters from
Glamour. Both bring fonts and tables that the client never uses. A build without
the tag works the same and is larger. After a merge into the glamour fork, run
`go build -tags glamour_minimal ./...` in it as well.

Never rewrite a fork's `main`. Older albedo commits pin commits of it, and a
build fetches them by hash.

Pushing needs an account that may write to `albedo.sh`. `tg auth setup-git`
configures a clone to push over HTTPS using the `tg` sign-in.

The bubbletea fork's tests run against upstream's ultraviolet, because their
terminal emulator sets cell styles by value. Its `cell_style.go` works with both
kinds of cells. Code that reads or writes `Cell.Style` directly compiles there
and fails to compile in albedo, so use those functions when a merge brings some
in.

## Pin a commit

The Go forks are `replace` lines in [go.mod](../cli/go.mod). Raise the `require`
line of the same module to the upstream release the fork contains, then lock
both:

```sh
go -C cli mod edit -replace=charm.land/glamour/v2=tangled.org/albedo.sh/glamour.git/v2@<commit>
go -C cli mod tidy
gomod2nix generate --dir cli
```

mist is a git dependency in the `gleam.toml` of the daemon and of each package
that imports it. Replace the commit in all of them and in every `manifest.toml`,
which [`test/packages.sh check`](workspace-packages.md#checks) compares. When
mist's own requirements change, update the daemon's manifest using
`gleam deps download` in `apps/albedo`, then run `test/packages.sh sync`.

glisten is a git dependency of mist alone. Pin its commit in mist's `gleam.toml`
and push mist, then replace both commits in every `manifest.toml`.

Nix needs no further hash. [gomod2nix.toml](../cli/gomod2nix.toml) has those of
the Go modules, and [gleam-deps.nix](../nix/packages/gleam-deps.nix) fetches
mist and glisten at the commits the manifest locks.
