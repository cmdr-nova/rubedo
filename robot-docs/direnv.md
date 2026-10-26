# direnv

a workspace's `.envrc` reaches the model's `run()` jobs once the person lets
it, the way direnv loads it into their own shell. the `direnv` extension
(enabled by default, `src/albedo/harness/extensions/direnv/`) owns it.

## the choice

the choice is per workspace, not per session: one answer covers every
session in the folder, the agents it spawns there included, so a folder asks
once. `direnv_folders(workspace, choice)` keeps it, `load` or `ignore`
(`folder.gleam`); nothing is stored for a folder nobody answered.

whether there is a file and whether direnv trusts it always come from direnv
itself: `GET /extensions/direnv/folders?workspace=` runs `direnv status
--json` in the folder (direnv 2.33 or later) and answers the file it would
load (in the folder or above it), `allowed`, the stored `choice`, and `ask`:
true while nothing is chosen, and again when the person chose `load` but the
file changed since, so direnv blocks it. `PUT` with `{"choice": "load"}` runs
`direnv allow <file>` first (409 `no_envrc` without a file, 503
`direnv_failed` when direnv refuses), then stores the choice; `ignore` only
stores it. it is the person's trust, so only they make it: the model has no
binding for it.

the daemon runs direnv with the kernel's own environment
(`albedo_python:clean_environment`), so `allow` writes the allow list the
kernel's `export` reads. direnv is looked up on the daemon's PATH, then where
package managers put it (`/opt/homebrew/bin`, `/usr/local/bin`, the nix
profiles), for a daemon started with a thin PATH; the kernel is told which one
to run. a remote workspace has nothing to load yet: the GET answers a
`problem`, and the kernel never asks again.

## in the kernel

`priv/python/albedo_plugins/direnv.py` brings `os.environ` up to date before
each `run()`, as direnv's shell hook does before each prompt. jobs inherit
`os.environ`, so everything the kernel starts after that (pipes, `files`
searches) sees the same environment.

- the first `run()` asks the `direnv.state` host route for the folder,
  whether to load, and the direnv to run. a folder with no `.envrc` in it or
  above it is never asked about again by that kernel, so it costs one host
  call per kernel.
- with `load`, it runs `direnv export json` in the workspace and applies the
  diff. direnv keeps what it loaded in `DIRENV_*` variables, so an unchanged
  file answers nothing in a few milliseconds, and an edited one (or a file it
  watches) reloads by itself. a first evaluation (a `use flake` building a dev
  shell) may take up to 600 s and holds that `run()` until it finishes.
- after `ignore` replaced `load`, the next `run()` exports from `/`, which
  takes back what was loaded.
- what direnv says (`direnv: loading …`, `direnv: export +FOO ~PATH`,
  `direnv: unloading`) prints into the cell, so the model sees why its
  environment changed. a blocked file is reworded to say the person can load
  it again with `/direnv` instead of telling the model to run `direnv allow`.
- it never raises: a host or direnv failure starts the job without the
  environment.

## clients

the tui reads the folder when a chat opens and after `/cd`. while `ask` is
true it shows a question above the composer (`this folder has a .envrc · load
it into run() jobs here?`, or that it changed since it was allowed). while the
composer is empty the question owns the letter keys: `y` loads, `n` ignores,
`esc` puts it away until the chat opens again, and every other letter is held
back, so the first letter of a prompt typed without reading never answers it.
a draft already in the composer keeps typing normally. `/direnv` is a page
with the file, its state, and `load` (ctrl+t, after a confirm naming the
file) and `ignore` (ctrl+x).
