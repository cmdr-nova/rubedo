# Repository instructions

Start with the [wiki index](robot-docs/README.md), the relevant subsystem page
and [shared project rules](robot-docs/contributing.md). Name the owning module
and check its callers and failure paths before changing behavior. Reuse the
existing owner. Investigate any disagreement between policy and code. Use
[design preflight](apps/albedo/priv/skills/design-preflight/SKILL.md) for
substantial implementation changes.

Update the canonical page with the behavior. Preserve caller guidance and keep
instructions self-contained. Follow the [wiki rules](robot-docs/AGENTS.md) when
editing the wiki. For shipped extensions, model tools, binding instructions,
callable commands or bundled skills, follow the
[model reference checks](robot-docs/testing.md#model-tool-reference). Preserve
patch notes when changing vendored code.

## Use the project tools

Use `nix develop`. Add dependencies only when asked. Follow the
[workspace package rules](robot-docs/contributing.md#keep-reusable-code-in-workspace-packages)
and [test policy](robot-docs/writing-tests.md). Run the
[checks for the change](robot-docs/testing.md#choose-checks) and affected
suites. Keep reports in `/tmp` and out of commits.

## Own private daemons

For manual experiments use a private `ALBEDO_HOME` and a launcher from
[test/snapshot-daemon.sh](test/snapshot-daemon.sh). Set `ALBEDO_PARENT_PID` to
the experiment owner's PID, not the short-lived CLI's. Use a private
`ALBEDO_STANDBY_DIR` or `ALBEDO_STANDBY=0`. Set `ALBEDO_NO_BROWSER=1` if a
command might open a browser.

Stop the daemon with `albedo daemon --stop` in the same environment. Check for
detached processes before reporting completion.

## Build UI from the design system

The web client has a design system: the parts in
[`web/src/lib/ui/parts`](web/src/lib/ui/parts) and a guide in
[`web/design`](web/design/index.html) that shows them. Start each UI change
there and compose screens from the parts. When a screen needs something new, add
it to the system as a reusable part first, then build the screen from it. The
[design system page](robot-docs/design-system.md) shows how.

The guide's examples import the client's own parts and screens with fixture
data, so changing a part changes its page, and `npm --prefix web run check`
fails when a change breaks the guide. A new part gets a guide page in the same
commit.

## Inspect UI changes

Render and inspect the changed states. For terminal screens follow the
[shot gallery procedure](robot-docs/tui-contributing.md#check-the-screen). For
the web client, build with `npm --prefix web run build`, run
`albedo web --no-open` against a private home and inspect desktop and phone
layouts in light and dark themes. Close the resources you started.

## Commit and publish

Every commit must follow Conventional Commits. Write the subject as
`type: imperative summary` or `type(scope): imperative summary`, for example
`fix(cli): preserve the selected session`. Explain why in the body when the
subject alone is insufficient.

Stage only your paths. Never stash or overwrite another contributor's work. Run
[the gate](robot-docs/testing.md#the-gate) before committing in either Git or
`jj` (`jj` skips Git hooks). Before merging with blocked, failing or stale CI,
run the gate locally, including applicable
[Nix checks](robot-docs/testing.md#choose-checks).

Push only to a destination the user authorized. Never push to `main` on your
own. When asked to create a pull request, tell the contributor that maintainers
require them to write the body and explain their reasoning in their own words.
Do not write it for them.

After a push or merge, monitor every workflow to completion. Verify failures
against the actual command, URL or derivation log. Fix failures and confirm the
follow-up pipeline passes, or report a verified external blocker with
reproduction output.
