# ACP client

A session on an [agent profile](models.md#agent-profiles) runs its turns through
an external coding agent that speaks the Agent Client Protocol over its stdio,
such as `agy acp`. The daemon stays the owner of the session: its transcript,
python kernel, inbox and settings. The agent owns its own loop, its model calls
and its conversation. This page covers the daemon side, which lives in
[`albedo/acp_client`](../apps/albedo/src/albedo/acp_client) and
[`session_agent`](../apps/albedo/src/albedo/session/session_agent.gleam). The
[ACP adapter](acp.md) is the opposite direction, an editor driving Albedo.

In this code an "agent" is the external program. An "ACP session" elsewhere in
the daemon means an editor-attached session.

## Modules

| Module                                                                               | Owns                                                                                    |
| ------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------- |
| [`jsonrpc`](../apps/albedo/src/albedo/acp_client/jsonrpc.gleam)                      | JSON-RPC 2.0 frames                                                                     |
| [`wire`](../apps/albedo/src/albedo/acp_client/wire.gleam)                            | ACP params and typed readings of what an agent answers and reports                      |
| [`connection`](../apps/albedo/src/albedo/acp_client/connection.gleam)                | One agent process and the JSON-RPC conversation over its stdio                          |
| [`keeper`](../apps/albedo/src/albedo/acp_client/keeper.gleam)                        | One session's agent across turns: its process, its conversation and its settings        |
| [`options`](../apps/albedo/src/albedo/acp_client/options.gleam)                      | Which `session/set_config_option` requests a conversation needs                         |
| [`agent_file`](../apps/albedo/src/albedo/acp_client/agent_file.gleam)                | The agent definition Antigravity is launched with, and its manifest entry               |
| [`prompt`](../apps/albedo/src/albedo/acp_client/prompt.gleam)                        | A turn's prompt blocks, and the earlier conversation as text                            |
| [`driver`](../apps/albedo/src/albedo/acp_client/driver.gleam)                        | One turn: stored rows, live output, python calls, steering, permission answers, stop    |
| [`bridge`](../apps/albedo/src/albedo/acp_client/bridge.gleam)                        | Conversation token to the turn that serves its python calls, and the listener's address |
| [`mcp_server`](../apps/albedo/src/albedo/acp_client/mcp_server.gleam)                | The MCP server with one tool, `python`                                                  |
| [`http_agent_mcp`](../apps/albedo/src/albedo/http/http_agent_mcp.gleam)              | The loopback route `POST /mcp/<token>`                                                  |
| [`session_agent`](../apps/albedo/src/albedo/session/session_agent.gleam)             | The session's keeper, and the turn as its worker runs it                                |
| [`agent_conversations`](../apps/albedo/src/albedo/storage/agent_conversations.gleam) | The table that keeps a session's conversation id and token                              |

## Where a turn forks

`session_turn.prepare_turn_pipeline` asks
[`session_provider.configured_agent`](../apps/albedo/src/albedo/session/session_provider.gleam)
before it commits a turn's inputs. An error, such as a program that is not
found, refuses the turn with its inputs still waiting, as a missing provider
does. `Ok(Some(choice))` becomes `session_run.Agent(choice)`, and `Ok(None)`
becomes `session_run.ModelLoop`.

[`session_run.start`](../apps/albedo/src/albedo/session/session_run.gleam)
builds the worker's closures as for any turn. For `Agent` and `turn.Turn` work
its worker runs `session_agent.run` instead of `loop.run`, with a
`tool_step.ToolStep` made from the same closures (commit, publish, tool
progress, kernel acquire) and the same steering drain. Compaction, summary and
background work never reach the agent:

- A compaction or a branch summary of a session an agent runs is refused
  (`session_worker.native_history`). Handing a summary to an agent is not built.
- A background call is refused in `session_turn.start_background`. A background
  call repeats a request a model was sent, and an agent's turns send none. The
  [warmer](../extensions/warm/README.md) therefore never warms such a session.
- A title or a side question goes to the profile's fallback. See
  [requests outside a turn](#requests-outside-a-turn).

## The agent's process

The session actor holds one
[`keeper.Keeper`](../apps/albedo/src/albedo/acp_client/keeper.gleam) in
`State.agent`. `session_agent.keeper` starts it at the session's first agent
turn, with the actor as its owner. The keeper is a process of its own, so the
actor never waits on the agent, and a turn's worker can be killed by Stop
without taking the agent with it.

Each turn's worker calls `keeper.open(keeper, spec)`. The keeper then:

1. Replaces the running agent when `spec.launch` differs from the launch it was
   started with. The launch is the executable, its arguments, its environment
   and the session's working folder.
2. Starts the agent when none runs, sends `initialize`, and refuses an agent
   that takes no MCP server over HTTP.
3. Uses the conversation already open when it belongs to `spec.profile`.
   Otherwise it reads the session's saved conversation and, when the profile
   matches and the agent advertises `sessionCapabilities.resume`, sends
   `session/resume` with the MCP address again. An agent that refuses the resume
   gets a new conversation instead.
4. Opens a new conversation with `session/new` otherwise.
5. Sends `session/set_config_option` for each setting that differs
   (`options.changes`), one at a time, reading the options the agent reports
   back.

The keeper ends its agent when the session actor exits (unload, close, deletion
or daemon drain), when `keeper.close` is called, and when a later launch
differs. It notices an agent that died by its monitor and starts another at the
next turn. A failed `open` ends the agent it was talking to, so the next turn
starts a clean one.

`open` waits on the keeper, on the keeper's exit and on the turn's stop latch. A
turn stopped while the agent is being readied ends as cancelled, and the keeper
finishes what it began for the next turn.

While the keeper readies the agent it refuses the agent's requests and drops its
notifications. After a turn the agent's events still go to that turn's worker,
which is gone, so they are dropped until the next `open` takes them back. A
request the agent makes between turns is therefore not answered.

## Conversation storage

Table `agent_conversations` maps a session to `(profile, conversation, token)`:
[`agent_conversations.gleam`](../apps/albedo/src/albedo/storage/agent_conversations.gleam).
`conversation.initialise` creates it, which is an
[additive](migrations.md#downgrades) change. Deleting a session deletes its row,
and [transfers](../apps/albedo/src/albedo/transfer/transfer.gleam) exclude the
table, because the agent keeps the conversation on the machine it ran on.

A new conversation is saved only once a turn has sent it its first prompt
(`keeper.told`). Until then it holds none of the session's history, so a turn
that failed or was stopped before prompting finds it new again and sends the
history again.

`session_configure` calls `session_agent.release` when a session's profile
changes. It ends the agent and deletes the row, because turns another profile
runs are not in the agent's conversation. Coming back to the agent opens a new
conversation from the transcript. Changing only the model or effort keeps the
conversation and sets the option at the next turn.

A profile rename does not rename the saved row's profile, so the next turn opens
a new conversation.

## Settings

[`options.wanted`](../apps/albedo/src/albedo/acp_client/options.gleam) holds a
conversation to three options:

| Option          | Value                                      | When it differs                                                     |
| --------------- | ------------------------------------------ | ------------------------------------------------------------------- |
| `model`         | The session's model                        | Always sent. An agent that refuses it fails the turn with its words |
| `thought_level` | `types.effort_name` of the resolved effort | Sent only when the agent lists the value among the option's choices |
| `mode`          | The profile's `agent.mode`                 | Always sent                                                         |

An option the agent does not report is left alone. A session whose effort
resolves to none keeps the agent's own level.

## System prompt

`session_agent.launch` decides how the agent reads Albedo's instructions
(`runtime.instructions`, which include the python binding documentation) and the
session's context blocks (`runtime.context`).

For `flavor: "antigravity"`:

1. [`agent_file.definition`](../apps/albedo/src/albedo/acp_client/agent_file.gleam)
   builds an agent definition whose body is the instructions and a paragraph
   that says how to call the python tool. Its frontmatter sets
   `excludeDefaultComponents: true`, `mainAgent: true` and `subagent: false`,
   and has no `tools` key. Antigravity then drops its own system prompt and
   keeps only `call_mcp_tool`, `list_resources`, `read_resource` and
   `manage_task`. Naming tools in the definition makes `agy` fail to start the
   turn.
2. The definition's name is `albedo-` and 16 hex digits of a SHA-256 of its
   content, so sessions with the same instructions share one file.
3. `agent_file.install` writes `<home>/acp/agents/<name>/agent.md` when it is
   missing, and adds `{"path": "<home>/acp/agents"}` to the `entries` of
   `~/.gemini/config/agents.json` when it is not listed. It keeps every other
   entry and field, and refuses to rewrite a manifest it cannot read as that
   object.
4. The agent is launched with `--agent <name>` after the profile's arguments.
   New instructions change the name, so the keeper starts a new agent process
   and resumes the conversation in it.
5. The context blocks go in `_meta.antigravity.systemPrompt.append` of
   `session/new` and `session/resume`.

Generated definitions are never deleted. Each distinct set of instructions
leaves one directory under `<home>/acp/agents`.

For any other agent the instructions, the tool paragraph and the context blocks
are one text. An agent that advertises `_meta.antigravity.systemPrompt.append`
takes it there. Any other is sent it in an `<instructions>` block ahead of the
first prompt of a new conversation.

Context blocks are read when a conversation opens. Memory or workspace notes
that change later reach the agent only in a new conversation.

## Prompt

A turn's prompt is the input that opened it
([`prompt.blocks`](../apps/albedo/src/albedo/acp_client/prompt.gleam)): text
blocks, and image blocks for pictures when the agent advertises
`promptCapabilities.image`. A clip, a picture with no payload, or a picture for
an agent that takes none is named in a text block instead. What steers the turn
later is sent the same way as a further `session/prompt`.

When the conversation is new and the session already has turns,
`session_agent.earlier` puts them ahead of the prompt as one text block:

1. It reads the transcript through the turn's opening commit and drops the
   turn's own opening rows.
2. It renders the rows as a request carries them
   ([`result_view.request_entries`](../apps/albedo/src/albedo/kernel/result_view.gleam)),
   with timestamps and python results in their request form.
3. It projects them through the session's compaction strategy without compacting
   (`runtime.project_view_scoped`), so folds stand in for the rows they
   replaced.
4. `prompt.history` writes them oldest first inside `<earlier-conversation>`,
   without thinking and without attachments.

A real handoff, where the agent's old conversation writes the summary, is not
built. Do not use an agent's own compaction command for it.

Results of calls a crash cut off are committed with the opening input but are
not part of the prompt. A resumed conversation does not see them.

## Requests outside a turn

[`session_provider.route`](../apps/albedo/src/albedo/session/session_provider.gleam)
answers where a session's own model requests go. For an agent profile that is
the profile `agent.fallback` names, with the fallback's own model, protocol and
saved effort. Titles and side questions use the route, record their requests
under the fallback profile, and project history for it. Without a fallback the
route is the extension's upstream, whose `stream` returns `types.Unsupported`.

`session_provider.configured_client` returns the route's upstream. Clip
admission and `/shake` read its image limits.

## Restart

A daemon restart cannot continue a turn an agent was running. When a session
loads at stage `model` or `tool` and `session_provider.runs_agent` is true,
`session.register_session` sets its stage to `interrupted` in the write that
registers it, and the session does not resume. Its next turn starts a new agent
process and resumes the saved conversation.

## What an agent turn does not do

- It records no provider request, so usage hours, spend and the context
  inspector show nothing for it. The final row carries the token counts the
  agent reported for the prompt.
- It does not call `refresh`, so a model switch queued by a parent applies after
  the turn, and the kernel is held for the whole turn.
- `Prompted` and `Stopping` hooks do not run. Hooks on a python call do.
- Permission requests are answered with the `allow_once` option
  (`driver.allow_once`).

## Check it live

1. Add an agent profile to a private home, as the
   [guide](../extensions/acp/guide.md) shows.
2. Start a daemon on that home and submit a turn that needs python.
3. Read the transcript: the user row, a `python` call, its result, and the
   agent's answer.

[`acp_probe`](../apps/albedo/test/albedo/manual/acp_probe.gleam) and
[`acp_turn_probe`](../apps/albedo/test/albedo/manual/acp_turn_probe.gleam) run
the lower layers against a real agent without a session.

## Related pages

- [All topics](README.md)
- [Models](models.md#agent-profiles)
- [Agent launch on a profile](settings.md#agent-launch-on-a-profile)
- [Sessions](sessions.md)
- [ACP adapter](acp.md)
- [`acp` extension](../extensions/acp/README.md)
