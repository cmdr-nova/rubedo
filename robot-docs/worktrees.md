# worktrees

Isolated version-control checkouts for the model and for spawned agents. The
`worktrees` extension owns the model-facing API; the VCS work is done by
whichever extensions contribute a `WorktreePlugin` (`jj`, `git`, and any other
that registers one: darcs, pijul, ...). Core logic lives in
`src/albedo/harness/worktree.gleam`; this extension only exposes it.

## Layout

A worktree lives at `$ALBEDO_HOME/wt/<repo-slug>/<name>` (`~/.albedo/wt/...`;
short on purpose, so unix socket paths stay under the AF_UNIX limit).
`<repo-slug>` is `<basename>-<8 hex of sha256(repo root)>`; `<name>` is 1-48
characters of `a-z A-Z 0-9 - _`. The id is `<repo-slug>/<name>`. Rows live in
the `worktrees` SQLite table (created by `worktree.initialise`), so origin,
path, and owning session stay known even when the VCS does not record paths.

`path` is the worktree root. `workspace` is the directory inside it matching the
subdirectory the worktree was made from (the same as `path` when made at the
repository root); a session or agent working "in" the worktree uses `workspace`
as its cwd. `origin` is the main-checkout workspace it came from; worktrees
made from inside a worktree trace back to the main origin, so origins never
chain. Links, memory, and the work ledger treat a worktree as its origin.

## WorktreePlugin

A provider is `worktree.Provider(kind, detect, create, list, remove)`:
`detect(dir)` returns a `Repo` when it owns `dir`; `create(repo, spec)` makes
the checkout at `spec.path` and returns `(revision, branch)`; `list(repo)`
reports the VCS's own worktrees; `remove(repo, name, path, force)` forgets one.
Providers are tried in registry order, first `detect` wins. The host collects
them into `host.Context.worktrees`.

## Python

```python
wt = await worktrees.create("scout", revision="main")   # Worktree
await worktrees.get("scout")             # id, name, path, or a Worktree
await worktrees.list(kind="jj")          # list[Worktree]
await worktrees.query("fix", session="self", all=True)  # Record(worktrees, count)
await worktrees.remove(wt, force=False)  # True; also `await wt.remove()`
```

- `create(name=None, *, revision=None, branch=None, kind=None, cwd=None)`: from the
  repository enclosing `cwd` (default: the calling session's workspace).
  In a colocated `.jj` + `.git` repo jj wins; `kind="git"` picks the git
  provider instead (error when no enabled provider has that kind).
- `query` / `list` filters: `query` (case-insensitive substring over id, name,
  path, workspace, repo, kind, revision, branch, session id, and owning
  session name), `repo` (a path: absolute, `~` or relative, expanded in the kernel; or any other text as a substring of a repo root), `kind`,
  `session` (`"self"`, `"parent"`, a name, a session id, or an `Agent`), and
  `all` (every known repo instead of the caller's). `session` filtering is done
  by the daemon; the rest in Python over the host's `{worktrees, sessions}` reply.
- `Worktree` is frozen: `id name path workspace repo origin kind revision
  branch session exists`. `session` is the session that works in it, if any.
  `exists` is false when the directory is gone.
- `remove` refuses while a session in the worktree is mid-turn unless
  `force=True`. Nothing deletes a worktree automatically.
- Failures raise `WorktreeError` (the host error), e.g. no enabled provider
  recognises the directory.

Host routes: `worktrees.create|get|list|remove`, all taking an optional `cwd`.

## Agents

`agents.self.spawn(..., worktree=wt)` and `agents.start(..., worktree=wt)` take
a `Worktree` (never a string); `worktree=True` makes a fresh one named after
the agent. The child's kernel and cwd are the worktree's `workspace`, the
session is attached to it (`wt.session`), and the handle exposes `agent.worktree`.
Closing an agent keeps its worktree and says so. See `agents.md`.

## Managed context

A session whose workspace is a worktree is told so (kind, name, path, origin) and
that memory and the work ledger are shared with the origin. Deleting a session
clears its worktree rows' `session` (`CleanPlugin`); the checkout stays.
