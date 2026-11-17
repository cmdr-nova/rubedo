# albedo_ext_agents

`albedo_ext_agents` creates child sessions and exposes family operations and
progress to the model.

- [`extension`](src/albedo_ext_agents.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/agents.py) exposes
  `agents.start`, `agents.get`, and `Agent.spawn`, plus child cancellation,
  messages, and cleanup.
- [`service`](src/albedo_ext_agents/service.gleam) exposes
  `POST /extensions/agents/sessions/{id}/{op}` for agent operations.
  [`extension.gleam`](src/albedo_ext_agents/extension.gleam) routes Python calls
  through the supplied session, mail, worktree, and kernel capabilities.
- The owned managed contribution adds family context and a stop hook for
  outstanding requests.

See [the agent sessions reference](../../robot-docs/agent-sessions.md).
