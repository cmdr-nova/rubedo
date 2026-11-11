---
name: orchestrating-agents
description: Plan, brief, supervise, and verify subagents. Use when delegating work, writing task briefs, coordinating a shared checkout, handling child reports, or checking a combined result before reporting completion.
---

# Orchestrating agents

Delegate useful independent work within the user's authorization. Keep one owner
for integration and the final report.

## Assign work

Order dependencies and establish shared interfaces before dependent tasks.
Prefer disjoint files and one owner for shared infrastructure. Coordinate edits
to shared files. Set concurrency from machine resources and project tooling,
including competing builds and locks.

Read `await agents.models()` before selecting an Albedo model. Respect requested
models and budgets. Listing does not prove account access, so check startup
failures before depending on a child.

Each brief needs the relevant request, constraints, examples, project docs, file
ownership, sibling responsibilities, shared contracts, allowed actions, and a
concrete deliverable. Preserve exact wording where interpretation matters,
without copying unrelated history. Specify focused checks and commands reserved
for integration. In a shared checkout, prohibit branch switching, stash, reset,
and overwriting unrelated work. Specify whether commits are allowed.

Use `verifier="..."` with `agents.self.spawn(...)` for an executable completion
check. Normal completion and parent submissions remain gated until it passes.
Ask questions with `await mail.request("parent", ...)`. Report unavoidable
blockers with `await mail.submit("parent", ..., blocker=True)`. The parent can
replace or clear an irrelevant condition with `child.set_verifier(...)`.

## Supervise and validate

Read the diff and verify consequential claims against source or observations.
Assess behavior and failure coverage, not test counts. Compilation or a passing
verifier does not establish every claim.

Diagnose stalled or incomplete work before replacing a child. Supply missing
contracts or evidence requirements. Stop replaced work and respect requested
models and budgets. Investigate unrelated-file failures and route them to their
owner instead of assuming a cause or overwriting in-flight work.

Require evidence for changed timeouts, retries, or fixture isolation. They may
be correct, but must not hide races. Check individual reasons in bulk reviews.

Children report focused checks and the revision or file state tested. One owner
runs the project's integration gate after combining changes. Rerun when inputs
changed, failures remain unexplained, or policy requires it. Use the project's
runner and resource rules instead of duplicating full suites or schedulers.

## Close and report

Check `git status`, including untracked files. Keep tests on private state. Stop
owned services and verify leftovers. `await child.close()` frees its kernel and
keeps messages and files. Its worktree needs separate authorized removal.

Send the parent the outcome, changed files or deliverable, checks and results,
and blockers or uncertainty. Link longer evidence instead of copying it. A bare
path is insufficient. Complete missing required work rather than claiming
success. Distinguish parent-verified evidence from child reports in the user
handoff.

Stage only named paths. Establish the intent of unclaimed deletions before
restoring or committing them. Publish only to an authorized destination. Showing
a demo does not authorize publication. Once the user is merging reviewed work,
stop changing it and report further work separately.
