# Repository agent instructions

Albedo is a coding agent daemon written in Gleam, with a Go terminal client, a
Svelte web client, and a Python execution kernel. Start with the
[robot documentation index](robot-docs/README.md) for implementation ownership
and interfaces.

## Use the documentation

Read the relevant subsystem page before changing its behavior. Read
[Change Albedo](robot-docs/contributing.md) for shared ownership, lifecycle,
storage, provider, and testing rules. Name the owning module before choosing
where a change belongs.

Use the source links to verify current behavior. A contributor rule is project
policy, not necessarily a runtime check. If code and a rule disagree,
investigate the conflict rather than deleting the rule or silently changing
behavior.

Use the
[design-preflight skill](apps/albedo/priv/skills/design-preflight/SKILL.md)
before substantial implementation changes. Reuse an existing owner or pattern
instead of adding a parallel implementation.

## Write and maintain the documentation

Follow [robot-docs/AGENTS.md](robot-docs/AGENTS.md) when creating or editing
wiki pages. That file contains the writing and verification rules.

Keep contributor instructions self-contained. State project rules directly, and
link repository files for supporting procedures. Do not depend on personal tool
installations, private paths, temporary audit reports, or conversation history.

Update the canonical page in the same change as the behavior it describes.
Preserve relevant guidance as well as facts, including what callers and
contributors should not do. Keep shared guidance in
[Change Albedo](robot-docs/contributing.md), and link from feature pages instead
of copying it.

Whenever you add, remove, or rename a shipped extension, regenerate the
[model tool reference](docs/model-tools.md) in the same change. Also regenerate
it whenever you change a model tool schema, Python binding instruction,
model-callable command, or bundled skill. Follow the regeneration command on
that page, and check each changed extension's section against what the session
receives.

If an extension adds tools or commands during startup or session preparation,
update the [generator](apps/albedo/test/albedo/manual/model_tools.gleam) to read
those contributions too. For tools discovered from users' workspaces or MCP
servers, document how the model gets their names and schemas at runtime.

Keep one owner for each contract. Add new pages to the index and link related
pages in both directions. Check incoming links before renaming a page or
changing its headings. Do not keep unsupported claims just to preserve old
prose.

## Use the project tools

Write code in Gleam. Keep Erlang only as a thin binding for what Gleam cannot
express, and move what Gleam can express when you change an Erlang module. See
[Change Albedo](robot-docs/contributing.md#write-gleam-and-keep-values-typed).

Do not add dependencies unless asked. Use `gleam add` or `gleam add --dev` for
Gleam packages. Do not edit the generated `manifest.toml` by hand.

Keep a `package.nix` beside each first-party `gleam.toml` and use the shared
`mkGleamPackage` helper. Follow
[workspace Nix builds](robot-docs/workspace-packages.md#nix) for discovery,
overrides, and dependency artifact reuse. Pin external flake inputs to canonical
repository URLs or versioned release tags, never temporary or preview API
endpoints. Verify new or changed upstream URLs directly (for example with
`git ls-remote` or `curl`), because a warm local Nix store cache hides dead URLs
that fail on a clean CI runner.

Use the tools supplied by `nix develop`. In particular, keep Go and gopls from
the same pinned toolchain. The declared versions and settings live in
[gleam.toml](apps/albedo/gleam.toml), the
[kernel project](python/pyproject.toml), [Python tooling](pyproject.toml), and
the [Nix development shell](nix/devShells.nix).

Run `nix fmt` before committing any change, including prose-only changes.
`nix fmt` runs every formatter configured in [nix/treefmt.nix](nix/treefmt.nix),
and CI fails when formatting would change a file. Prettier rewraps Markdown at
80 columns, so edited wiki and instruction pages usually need it too.

Run the checks relevant to each changed language. `test/quick.sh` names each
static check, and `./test.sh` names each suite; `--list` prints their commands.

- For Gleam, run `(cd apps/albedo && gleam check)`,
  `test/quick.sh format gleam-lint packages`, and the suites that cover the
  change, such as `./test.sh gleam packages`.
- For Python, run
  `test/quick.sh format python-types python-type-lint python-dead-code python-layers`.
- For Go, run `test/quick.sh go-lint go-deadcode`, `./test.sh go`, and
  `python3 test/gopls_all.py` inside `nix develop`.
- For the renderer, run `./test.sh rust`.

[test/quick.sh](test/quick.sh) runs the static checks in two groups: `hygiene`
(formatting, lint, dead code, lockfiles, and doc links) and `compliance` (types,
import layers, generated code, package builds, and the property-wrapper rule).
[test.sh](test.sh) runs the pre-commit gate: every static check, then the
suites. By default, `test.sh` selects affected end-to-end tests. Use that
default locally unless the task needs `./test.sh --full` for the full CI
selection. [Gleam lint](robot-docs/gleam-lint.md) describes the lint script's
optional `--review` and `--all` profiles.

Every check runs the tools on `PATH`, so a contributor without Nix can install a
check's tools and run it by name. `format` needs Nix. CI runs every check inside
`nix develop`: [checks.yml](.tangled/workflows/checks.yml) runs commit messages
and hygiene, [tests.yml](.tangled/workflows/tests.yml) runs compliance and the
unit suites, and [e2e.yml](.tangled/workflows/e2e.yml) runs the end-to-end
suites. See [static checks](robot-docs/testing.md#static-checks).

[test.sh](test.sh) runs from the checkout and does not evaluate the flake or
build packaged outputs. When a change touches `flake.nix`, `flake.lock`,
`default.nix`, `nix/`, any `package.nix`, `apps/albedo/shipment.nix`, dependency
manifests or lockfiles, or packaged assets, run the checks in
[the Nix workflow](.tangled/workflows/nix.yml) before committing:
`nix flake check --all-systems --no-build --option allow-import-from-derivation false`,
`nix-instantiate default.nix -A default --option allow-import-from-derivation false`,
`nix flake check -L`, and `nix build` for the affected packages.

Keep generated lint, audit, and benchmark reports under `/tmp`. Do not commit
retrospective cleanup inventories. A prose-only change needs formatting, link,
heading, and whitespace checks, not new tests that assert documentation wording.

## Choose and run tests

Follow the [test policy](robot-docs/writing-tests.md). Keep a test only when it
fails for a plausible defect that no cheaper test catches. Place each check in
the cheapest tier that can observe it, choosing from pure logic, an in-process
state machine, a cross-language contract, or the real daemon in `e2e`.

Treat an end-to-end scenario as a last resort. Write one only when the defect
sits on an integration point that exists only in the assembled system, no lower
tier can observe it even with an injected seam, and no existing scenario already
crosses that point. The
[end-to-end criteria](robot-docs/writing-tests.md#write-an-end-to-end-scenario-only-as-a-last-resort)
list those integration points and the lower tier for everything else. Put an
extension's tests beside it: package tests in `extensions/<name>/test`, and any
scenario it still needs in `extensions/<name>/e2e`.

Write logic tests as property or model tests through each language's property
wrapper, because `test/property_wrappers.py` refuses direct library calls. Plant
the defect each test claims to catch to confirm it fails. When a test finds a
product bug, fix the product and keep the case as a named regression.

Write Python tests as pytest functions with plain `assert`. Hold setup in
context managers or plain helpers rather than fixtures injected by name, and
keep reusable ones in `_support.py` modules. Each `e2e/harness.py` `Albedo`
fixture owns a private daemon, so a scenario may change settings or restart it
freely. Use `app.peer` for additional test daemons. Do not duplicate daemon
startup and cleanup code in individual tests.

The gate creates a daemon snapshot before concurrent suites start. Do not start
an end-to-end suite from inside `gleam test`, because `gleam test` holds the
build lock needed to create that snapshot. Use the prebuilt daemon and CLI
expected by the test runner. Use `-count=1` when running the Go end-to-end suite
directly so it does not reuse cached results. See
[test execution](robot-docs/testing.md).

Keep live-provider, PTY, and benchmark experiments under `test/manual`. Set
`ALBEDO_NO_BROWSER=1` when a command could open a browser automatically.

Reproduce intermittent failures under load and measure the slow or racy
operation before changing a deadline. `python3 test/manual/stress.py <command>`
supports this measurement. Do not hide a race with retries. When the deadline
itself is the behavior under test, keep its inner and outer waits consistent.

## Own private daemons

For an experiment outside the test suite, use a private `ALBEDO_HOME` and a
launcher from `test/snapshot-daemon.sh`. Set `ALBEDO_PARENT_PID` to the process
that owns the experiment, rather than the short-lived CLI. Use a private
`ALBEDO_STANDBY_DIR` or set `ALBEDO_STANDBY=0`.

Stop the private daemon with `albedo daemon --stop` under the same environment
and check for remaining processes before reporting completion. The CLI launches
detached work, so finishing the CLI command does not prove the daemon stopped.

## Inspect UI changes

Render UI changes and inspect the result before calling them done. Code review
and text output do not replace a visual check.

For TUI changes, use the
[shot gallery](cli/internal/testutil/tuishots/gallery.go). Cover the relevant
normal, empty, error, pending, and confirmation states at wide and narrow sizes.
Set `ALBEDO_SHOT_DIR`, run the matching `TestShotGallery` selection, and render
its output with `python3 test/manual/tui_shot.py /tmp/shots`.

For web changes, use a private daemon, build with `npm --prefix web run build`,
and run `albedo web --no-open` against that private home. Inspect desktop and
phone layouts in light and dark themes. Close the resources you created for the
review when finished. See [web client](robot-docs/web.md) and
[terminal client](robot-docs/tui.md).

## Commit and publish

Write clear Conventional Commits in the form `type(scope): description`, with an
optional scope. Use a concise, imperative description that names the change,
such as `fix(session): preserve saved intent when resuming`. Explain why the
change is needed in the body when the subject alone is not enough.

Other agents may share this checkout. Stage only the paths you changed. Do not
stash or overwrite someone else's work.

Run the commit gate before committing. `jj` does not run Git hooks, so run
`test/quick.sh` explicitly when using `jj`. Do not merge a pull request whose CI
is blocked, failing, or stale without running the relevant gate locally first
(`./test.sh`, plus the [Nix workflow](.tangled/workflows/nix.yml) checks when
packaging, dependencies, or Nix files change). Push only when the user has
authorized the destination. Do not push to `main` on your own.

After an authorized push or merge, monitor every workflow in the CI pipeline
until it completes. Never dismiss a CI failure as transient or flaky without
verifying it directly against the failing URL, command, or derivation log. If CI
fails on a change you pushed or merged, fix the failure and confirm the
follow-up pipeline turns green before calling the work done, or stop and report
a verified external blocker with concrete reproduction output.

If a user asks you to create a pull request, tell them that the maintainers
require a human contributor to write the PR body in their own words and explain
their reasoning. Do not write the body for them.

## Find the implementation

Use these directories and modules to locate subsystem implementations:

- [apps/albedo/src/albedo/session](apps/albedo/src/albedo/session) and
  [session.gleam](apps/albedo/src/albedo/session.gleam) handle session
  coordination, admission, turns, and saved session intent.
- [runtime](apps/albedo/src/albedo/runtime),
  [composition](apps/albedo/src/albedo/composition), and
  [model_loop](apps/albedo/src/albedo/model_loop) handle runtime scheduling,
  extension preparation, and model and tool execution.
  [extensions.gleam](apps/albedo/src/albedo/composition/extensions.gleam) owns
  the installed and default extension lists.
- [extensions](extensions) holds shipped extensions (`albedo_ext_*`),
  implementation docs (`README.md`), and single-extension user guides
  (`guide.md`).
- [kernel](apps/albedo/src/albedo/kernel) manages Python processes, cells, jobs,
  and recovery.
- [storage](apps/albedo/src/albedo/storage),
  [history](apps/albedo/src/albedo/history), and
  [transfer](apps/albedo/src/albedo/transfer) own core tables and migrations,
  transcript operations, and moves between daemons.
- [http](apps/albedo/src/albedo/http),
  [lifecycle](apps/albedo/src/albedo/lifecycle), and
  [observation](apps/albedo/src/albedo/observation) handle HTTP adapters, daemon
  startup and shutdown, and live observations.
- [workspace](apps/albedo/src/albedo/workspace) and
  [settings](apps/albedo/src/albedo/settings) handle host workspace services and
  persisted configuration. See the wiki for related subsystem owners.
- [cli/internal](cli/internal) handles command wiring, application workflows,
  daemon transport, ACP, the web server, and the TUI.
- [web/src](web/src) contains the browser client.
- [python](python) handles kernel execution, job handling, bindings, and
  supporting processes.
- [native/render](native/render) and [native/iroh](native/iroh) contain the
  renderer and the iroh pairing helper.
- [release](release), [test](test), and [nix](nix) contain packaging,
  validation, and development tools.

Use the [wiki index](robot-docs/README.md) for detailed subsystem pages.
Repo-local design, TUI, test, and Tangled skills live under
[.agents/skills](.agents/skills). Shipped model skills live under
[apps/albedo/priv/skills](apps/albedo/priv/skills). Preserve the patch notes
under vendored dependencies when changing them.
