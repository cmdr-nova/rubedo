---
name: orchestrating-agents
albedo-requires: agents
description: Plan, brief, supervise, and verify subagents. Use when delegating work, writing task briefs, coordinating a shared checkout, handling child reports, or checking a combined result before reporting completion.
---

# Orchestrating agents

Delegate useful independent work within the user's authorization. Keep one owner
for integration and the final report.

Split work by the context each part needs. A child pays off when its part needs
reading you would not otherwise do, or runs long enough to overlap with other
work. It starts without your context, so a lookup or edit you could finish in a
few calls is cheaper to do yourself. Do not assign fixed roles in advance.

## Assign work

Establish shared interfaces and order dependencies before starting dependent
tasks. Assign disjoint files where possible, and keep one owner for shared
infrastructure. Coordinate edits to shared files. Base concurrency on machine
resources and project tooling, accounting for competing builds and locks.

Read `await agents.models()` before selecting an Albedo model. Respect requested
models and budgets. A listed model may still lack account access, so check
startup failures before depending on a child.

### Write clear task briefs

Include these items in every brief:

- The relevant request, constraints, examples, and project docs.
- File ownership, sibling responsibilities, and shared contracts.
- Allowed actions, reserved integration commands, focused checks, and a concrete
  deliverable.

Preserve exact wording where interpretation matters, without copying unrelated
history. Specify whether commits are allowed. In a shared checkout, prohibit
branch switching, stashing, resetting, and overwriting unrelated work.

Use `verifier="..."` with `agents.self.spawn(...)` for an executable completion
check. Normal completion and parent submissions remain blocked until that
verifier passes. Ask the parent questions with
`await mail.request("parent", ...)`. Report unavoidable blockers with
`await mail.submit("parent", ..., blocker=True)`. The parent can replace or
clear an irrelevant condition with `child.set_verifier(...)`.

## Supervise and validate

Read the diff and verify consequential claims against source or observations.
Assess behavior and failure coverage, not test counts. Compilation or a passing
verifier does not establish every claim.

Diagnose stalled or incomplete work before replacing a child. Supply missing
contracts or evidence requirements. Stop replaced work and respect requested
models and budgets. Investigate unrelated-file failures and route them to their
owner instead of assuming a cause or overwriting in-flight work.

Require evidence when a child changes timeouts, retries, or fixture isolation.
Those adjustments may be right, but they must not hide races. In bulk reviews,
check each item's reason individually.

Children report focused checks and the revision or file state tested. One owner
runs the project's integration gate after combining changes. Rerun the gate when
inputs changed, failures remain unexplained, or policy requires it. Use the
project's runner and resource rules instead of duplicating full suites or
schedulers.

## Close and report

Check `git status`, including untracked files. Keep tests on private state. Stop
owned services and check for leftover processes or files. `await child.close()`
frees the child's kernel while keeping messages and files. Removing a child's
worktree requires separate authorization.

Send the parent these details in your report:

- The outcome and changed files or deliverable.
- Commands run and their results.
- Remaining blockers or uncertainty.

Link longer evidence instead of copying it, and summarize what it shows rather
than giving a bare path. Complete missing required work instead of claiming
success. Distinguish parent-verified evidence from child reports in the user
handoff.

Stage only named paths. Establish the intent of unclaimed deletions before
restoring or committing them. Publish only to an authorized destination. Showing
a demo does not authorize publication. Once the user is merging reviewed work,
stop changing it and report further work separately.
