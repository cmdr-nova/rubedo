# agents

a subagent is a session with a parent. a message is mail. both are daemon primitives; the `mail` and `agents` extensions (on by default) give the model its python surface.

## python

```python
m = await agents.models()                     # required once before spawning
kid = await agents.self.spawn("map every wake path", name="scout", model=m[0],
                              deliverable="notes/wakes.md",
                              verifier="test -s notes/wakes.md")   # returns at once
await mail.submit(kid, "also cover schedules")               # or "parent", a name, a session id
kids = await agents.self.children()           # snapshots: running, closed
await kid.switch("provider/model")             # {model, pending}; next request, same turn
await kid.set_verifier("make check")           # replace its verifier; None clears it
await kid.cancel()                            # stop its turn, keep everything
await kid.cancel(tree=True)                   # ...and the turns of everything beneath it
await agents.cancel_all()                     # every child and descendant (tree=True by default)
await kid.close()                             # done: keep messages + files, free the kernel
other = await agents.get("a1b2c3")            # "parent", a family name, or any session id
page = await other.messages(seq=0)            # page of its rows: content, next_offset
one = await other.messages(7, through=7)      # exactly row 7; limit/offset count characters
hits = await kid.search_messages("error")     # rows by seq, kind and preview
older = await kid.search_messages("error", before_seq=7)  # also after_seq
await agents.progress("on turn.gleam now")    # shows in /agents, starts no turn
mine = await resources.query(session="self")  # this session's processes and totals
found = await resources.query("cargo", cwd="~/proj/albedo")   # across sessions
```

- `running=False` means no active turn. A new child can be waiting for kernel
  preparation with an empty transcript; neither observation proves spawn failed.
  End the parent turn and wait for mail instead of cancelling on that snapshot.
- `effort` optionally overrides a tier supported by the selected model. When
  omitted, agent creation selects `medium` if supported; otherwise it uses the
  first listed tier among `high`, `xhigh`, and `max`, or the last listed tier
  when none of those are available. Models without supported tiers leave effort
  unset. This selection does not inherit the parent's current effort or the
  provider profile's saved effort. Unsupported explicit tiers are rejected
  before creation; when supported tiers are available, the error lists them.
- spawn never returns the child's answer: the answer arrives later as `<mail>` and starts the parent's next turn. a child about to end its turn without answering is reminded once (a [hook](hooks.md)); one that still ends without answering forwards its last message, marked `unreviewed`. a child whose turn fails formats the error in plain words (`daemon/child_failure.gleam`: quota exhausted, rate limit, credential, timeout, provider unavailable, or a cleaned one-line error, followed by its last message if any); when an idle parent receives a failure letter it holds 400 ms so siblings failing together merge into one grouped `unreviewed` summary (`agents stopped together: N stopped due to ...`) instead of interrupting the parent one by one. The parent's status reads `preparing` during the hold, so a client that waits for it to settle does not move on before the failure turn starts.

- `verifier` is an optional shell command stored on the child's `session_family` row (up to 4096 characters). When set, normal `mail.submit` to the parent and `Stopping` while a reply is owed run the command in the child's workspace (in its own process group, 300 s timeout) and refuse with its exit status and output until it exits 0. To ask questions or clarify without completing, the child uses `await mail.request("parent", ...)`; to report an unavoidable blocker when the verifier fails, `await mail.submit("parent", ..., blocker=True)`. Mail to siblings or other sessions is unaffected. The parent (and only the parent) changes the command with `await child.set_verifier(command)` or removes it with `set_verifier(None)`; the same 4096-character limit applies, the next check uses the new value (none after a clear), and the child gets a note in its transcript so it stops working around the old one. Clear a verifier that can no longer pass, such as one that depends on a merged branch or a deleted worktree.
- names resolve inside the family (children, siblings, parent); anything else takes a session id.
- any session may look up and read any other: `get`, `messages`, and `search_messages` resolve names and ids the way mail does, and closed agents stay readable. cancel and close work on your own children only. `cancel(tree=True)` and `cancel_all()` stop parents before their children, so a stopped agent cannot answer by spawning, and answer the sessions that were running; they never close or delete anything. the model cannot delete an agent; it asks the user.
- `models()` names every entry's profile as `provider/model` (a bare entry from an older daemon is prefixed with the caller's provider), the caller's own
  model first and its own profile's models included, so which profile a choice
  runs on is always visible. spawn and switch still accept a bare model id: it
  stays on the caller's profile when that lists it, else moves to the one other
  profile that does. A caller's list already at hand ([model
  lists](models.md#model-lists)) is read alone; one that must be fetched is
  asked together with every other profile's, so a lookup waits at most one
  first fetch (8 s), and the caller's answer still decides before any other's. A legacy session with no provider recorded resolves as the flat config's profile.
- `switch(model)` is the legacy Standard choice: even when selecting the same model, it clears a saved Daybreak Blue intent at the switch boundary before the next provider request. It never installs a Standard upstream while the saved configuration still says Blue.
- `switch(model)` accepts a bare model id or `provider/model`, like spawn, but
  refuses any id no profile lists. It returns `{model: "provider/model", pending:
  bool}`: idle sessions change now; a running request and its tools finish on the
  old model, and the next request uses the new one. It never cancels the turn,
  replaces the kernel, or changes the default for new sessions. A second switch
  replaces the pending one. Unsupported current effort falls back to a supported
  profile default, then the catalog default, as for a normal session switch.
  History is checked before acceptance and projected again at the boundary. If
  new output cannot transfer, the old model stays selected, no switch note is
  written, and the caller receives mail explaining the failure. At application,
  configuration and a user note from origin `model switched` commit together.
  The note follows the finished step's tool results and is visible to context,
  forks and transcript reloads. Switch, cancel and close share the ownership rule
  (your own children or root peers).
- limits: 3 deep and 12 open children per parent by default, set in the daemon's `subagents` settings section (`maxDepth`, `maxOpenChildren`; -1 for no limit; see [settings](settings.md#extension-settings)), and fixed at 1 MiB per letter and 1000 undelivered letters per session.

## resources

`await resources.query(query="", process=None, cwd=None, session=None)` answers
what sessions' processes use across every session with a kernel: `query` keeps
processes whose name, command, or owning session name/id contains the text
(case-insensitive), `process` matches only the process name or command, `cwd`
keeps those running in that directory or below (a relative or remote path
matches as a substring), and `session` (`"self"`, `"parent"`, a session name or
id, or a handle) limits the answer to one session. It answers
`{sessions, processes, session_count, process_count, cpu_percent, memory_bytes,
rss_bytes, total}` counting the matches, where each session entry is `{session,
name, cwd, process_count, cpu_percent, memory_bytes, rss_bytes, total,
processes}` and each process is `{pid, ppid, pgid, session, job_id, name,
command, cwd, cpu_percent, rss_bytes, memory_bytes, elapsed_seconds}`. Without
`session`, only sessions with a match are listed.

The daemon (`harness/extensions/agents/resources.gleam`, host call
`agents.resources`) only says who owns what: each session's name and workspace
plus the kernel pid and group and the job groups its kernel last reported
(`kernel_links`, else a staging `kernel_stages` row). `priv/python/albedo_resources.py`
reads the live table with `ps` and attributes a process to a session when it is
in the group of one of its jobs (`job_id` set) or its kernel, or descends from
one that is. Members that a process which left the job's group still parents
(`albedo_proc.adopted`, e.g. ssh's ControlPersist proxy) belong to nobody.
Jobs the calling kernel has just started are spawned and counted before
sampling, so a `run()` on the previous line is visible. `memory_bytes` is the
physical footprint on macOS and the resident set elsewhere; `cwd` is the
process's own (`/proc` or libproc), else the session's.

The sample is of the machine the calling kernel runs on. Sessions whose
workspace is on another host are left without processes rather than matched
against this machine's pids.

## root peers, roles, and snapshots

`agents.start(task, name=None, model=None, cwd=None, role=None, effort=None)` creates a root peer
rather than a child. The task is delivered as a request, and only the starter may
close or cancel that peer. `agents.set_role(text, id=None)` stores optional free-form
role text (trimmed to 512 characters). `agents.sessions` reports `role`,
`started_by`, `pinned`, and bounded `owed`/`awaiting` request counts.

## mail delivery

a letter is stored first and marked delivered in the same transaction that writes it into the recipient's transcript. an idle recipient accepts it for a turn (kernel preparation may still be pending); a running one reads it at its next step.

the Python receipt `delivered` means accepted by an idle recipient, not that a provider request has started; `queued` means it waits behind a turn, and `pending` means it is stored for retry. undelivered letters retry every 15 seconds, so a restart or a session that is not running yet loses nothing. Closed children keep their undelivered letters but do not run them; close also prevents pending kernel preparation from admitting them. webhook deliveries are letters from outside, and wait for an idle session.

## the orchestrator view

`ctrl+o` or `/agents` in a session shows its whole tree live: running agents pulse with their token rate, mail travels the edges as blocks. tab picks an agent, enter opens it (typing there is you, as the user), text + enter sends to it, `/spawn <name> <task>` starts a child under it. Siblings follow [the order of agents](#the-order-of-agents), and closed leaves fold into one `▸ N closed` dot: with the composer empty, enter or → on it shows them (they hang below it), enter or ← folds them again, and an agent inside a fold that becomes selected opens it. `ctrl+f` finds an agent by name, address or model, since typing on the canvas writes to the agent: each key selects the best match, opening the fold of a closed agent it finds and dimming what it does not, ↑↓ or tab steps through the matches, enter stays there and esc goes back.

The selected agent's card shows its status, latest delivered task or message
from its parent, and latest progress. Request and progress previews are bounded
to 512 characters. A new parent request clears the previous progress; peer mail
does not replace the request. Progress starts no turn and is replaced in place.
Idle means idle, including after restart; it does not imply the task is complete.
Narrow terminals show the card below the graph. Mail animation deduplicates IDs
with a bounded cache, while distinct messages with identical text remain visible.

The view reads `GET /sessions?family_id={root_id}` and subscribes
to the same collection with `Accept: text/event-stream`. The collection stream
reads matching session IDs in one database snapshot. Each invalidation advances
the subscriber filter revision and admits its named sessions before publication.
A refresh installs its IDs only if that revision is unchanged, so an older read
cannot remove a newly admitted child. A later refresh removes sessions that no
longer match. Child creation and messages use the core session and input resources. The
[HTTP contract](../docs/http-api-design.md#collection-watch-and-overload)
defines activity replacements, mail animation metadata, and invalidations.

The Go adapter decodes known events before delivery. Malformed known events
fail the stream; unknown event kinds are ignored. The daemon supplies bounded
tool progress under `tool_progress: 1`. Clients render it without reconstructing
arguments or guessing Python intent. For Python cells, progress carries a derived title (from the leading # title comment or first code line, up to 160 scalars) as soon as the first line completes, so long cells retain their label even after the streaming code preview scrolls past its 512-codepoint window. Settled tool history entries and stream tool events also carry this derived title in tool.title (derived in bounded O(1) time from the first 512 scalars of arguments, up to 160 scalars), so clients no longer derive titles or need full arguments when payloads exceed stream limits; if reaching the first code or comment line takes more than 512 scalars, title is null and clients fall back to line 1.

## the order of agents

Both clients order an agent's siblings by one rule: the web client's agents menu and tree (`web/src/lib/agentTree.ts`, `agentRank`, `ranksOf`) and the TUI's orchestrator view (`cli/internal/tui/agents_order.go`, `rankOf`, `rankChildren`). Working agents come first, then idle ones, then closed ones; within each, the latest turn first (`activity_at`, which moves when a turn starts or ends, not while it runs); among equals, oldest first by `created_at`, then by id, never by name. A branch ranks by the lowest rank in it, so an idle parent with a working agent below it comes up with that agent.

Two or more closed leaf agents (closed, with no agents below them) under one parent fold into one `▸ N closed agents` node, newest turn first inside it; a single closed leaf shows as itself. A fold opens on demand. `web/scripts/agent-order.test.mjs` and `cli/internal/tui/agents_order_test.go` pin the same cases.

Rows hold still under the reader: an agent keeps the rank it had while the web menu is open or a tree card is hovered, and in the TUI for 3 s after the selection moves (`agentsHold`, renewed by each key) and while its search is open. An agent that joins meanwhile takes its own rank. The TUI's selection follows the agent, not the position, so a reorder never moves it to another agent.

## Stream overflow and refresh

The initial batch contains ready and reset controls. Subscriber byte and event
limits apply before payloads enter mailboxes; wakes are coalesced. Publication
does not wait for a client to read its socket.

Overflow discards queued deltas, emits an overflow control when the socket can
accept it, and closes the stream. The client resubscribes and refreshes the
authoritative family. That refresh replaces names, relationships, closed state,
status, and activity. Replies from an older attachment cannot repopulate the
view. Disconnect releases subscriber state without another publication.
Drafts and pending action results survive recovery. Terminal failures remain
visible; ctrl+l starts a fresh attachment.

## swarm overhead

kernel boots queue behind four slots. each boot owns only its session's composition,
and each kernel's host callback captures only its routes, store handle, and session
id—not a snapshot of the other agents. run waits on process-exit notifications,
not periodic exit checks; descendant cleanup and deadlines still apply.

session replay retains at most 256 events or 992 kib, evicting incrementally rather
than copying the full window per token. missing events require a transcript reset.
the orchestrator feed batches every 100 ms and skips activity serialization when
nobody is watching.

a child's or peer's provider and model are resolved before the registry is asked
(`daemon/child_models.gleam`, called from the agents seam and from
`PUT /sessions/{id}`), and `agents.models()` never reaches the registry: listing a
generic profile's models can wait on its endpoint, and the registry answers every
request in the daemon. resolution lists only the profiles a choice needs.

run jobs start at once, at low priority (`nice`, and utility QoS on macOS), so a
busy swarm yields to the person at the machine. jobs never pause for admission,
and their deadlines count wall time after the program starts.

## deletion failures

Direct parent deletion requires a successful child lookup. Tree deletion collects the child-first walk before deleting any session. A failed lookup returns an error and leaves the sessions intact. A failure during deletion still reports how many sessions were already deleted.

## requests, roles, and peers

`await mail.request(to, body)` creates a request; the recipient owes the sender until it sends any letter. Peer messages do not create obligations; a child still owes its parent after a task or ordinary message. `await mail.open()` returns bounded `owed` and `awaiting` entries. A letter to a session that moved to another daemon goes on there (robot-docs/workspaces.md, "mail and handles after a move"): its receipt is `queued` with `forwarding` saying where it waits (`queued for vassago, unreachable since …`), and `mail.open()` entries carry the same field. One that waits a day comes back as `not delivered: …`, which closes an open request. Names, "parent" and handles keep working across the two daemons; calls on a relative the daemon can't reach are refused with `<name> lives on <host>, which this daemon can't reach; ask from there`. `await agents.set_role(text, id=None)` stores optional trimmed metadata for workspace views; it is not prompt context.

Peers are root sessions started with `await agents.start(task, name, model, cwd=None, role=None, effort=None)`. They have no family parent and do not count against child limits. The starter alone may cancel or close its peers. A peer's context names its starter and tells it to answer the starter's requests with `mail.submit(<starter id>, result)`. Without it, peers answered in their last message and spent two more requests resending it as mail after the reminder. Session snapshots expose role, provenance, pinned state, and open request counts.

## Blue child opt-in

`agents.models()` still returns canonical `provider/model` strings. `agents.models(cyber_access="daybreak_blue")` filters the selected account of each profile by its authenticated Blue advertisement and reports metadata/credential errors, rather than treating unknown as unsupported. `agents.self.spawn(..., cyber_access="daybreak_blue")` explicitly opts the new child in; ordinary children and root peers remain standard. A human fork preserves the source session intent. An underlying model/provider change clears Blue; effort-only changes do not. A child’s fresh session ID may resolve a different unpinned account from its parent: discovery describes the parent-resolved account, not a guarantee that the child can run. Its first request validates its own actual account and fails closed before any Standard stream; pin the profile to a Blue-eligible account for reliable child opt-in.

## worktrees

`agents.self.spawn(..., worktree=True)` and `agents.start(..., worktree=True)` first create a worktree (`worktree.create_for_agent`, named after the agent) of the repository at the parent's cwd (`start`: its `cwd` argument when given), then spawn the session with the worktree's workspace as its cwd, so its kernel runs there. `worktree=wt` takes a `Worktree` from the `worktrees` tool instead (python sends its id; a bare str is a `TypeError`, and `worktree=False` or `None` means the parent's workspace). After the session exists, the host binds it to the worktree with `worktree.attach_session`.

Failed spawns remove a worktree that `worktree=True` just created; a passed `Worktree` is never touched. Every `Agent` handle carries `cwd` and `worktree` (a `Worktree` or `None`, found by `worktree.for_session`), and the child's or peer's context says which worktree it is running in. Worktrees are never removed implicitly: `child.close()` prints `worktree <id> (<path>) will not be deleted automatically; call await worktrees.remove(<id>) to delete it.` Removal is the explicit `worktrees.remove(id)`.
