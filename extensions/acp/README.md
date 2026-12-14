# ACP agents (`albedo_ext_acp`)

`"acp"` ([`extension.gleam`](src/albedo_ext_acp/extension.gleam), on by default)
is the provider for saved profiles whose turns an external coding agent runs.
The agent is any program that speaks the Agent Client Protocol over its stdio,
such as Google's `agy acp`. It signs in by itself, so the extension holds no
credential and has no sign-in.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"acp"`),
  `ProfileModelPlugin`, `AgentPlugin`

A profile names its agent in the `agent` object that
[SDK profile decoding](../../packages/albedo_sdk/src/albedo_sdk/profiles.gleam)
validates. See
[agent launch](../../robot-docs/settings.md#agent-launch-on-a-profile) for its
fields and [agent profiles](../../robot-docs/models.md#agent-profiles) for
models and efforts.

- `AgentPlugin` answers with
  [`launch.from_profile`](src/albedo_ext_acp/launch.gleam). It finds the first
  item of `command` with `albedo_ports.find_executable` and reads each
  `{"env": "VAR"}` reference from the daemon's environment. A profile without an
  `agent` object, a program that is not found, and a reference to an unset
  variable are errors that name what is missing.
- The catalog lists the `agent.models` of every saved `acp` profile.
  `ModelCatalog.list` receives the extension and an endpoint, not a profile, so
  two `acp` profiles for different agents list each other's ids. A lookup
  answers only for an id an `acp` profile lists or has as its `model`, with the
  efforts below and no limits. Both read `config.json` in `settings.home()`.
- `ProfileModelPlugin` accepts `low`, `medium`, `high`, and `xhigh` for every
  model, the values of `agy acp`'s `thought_level` option.
- `ModelProviderPlugin` resolves an upstream whose `stream` fails with
  `types.Unsupported`. It exists for the callers that read a session's upstream
  outside a turn, such as clip admission, which reads its image limits.

The agent client itself lives in the daemon under
[`albedo/acp_client`](../../apps/albedo/src/albedo/acp_client).
[`session_provider.configured_agent`](../../apps/albedo/src/albedo/session/session_provider.gleam)
resolves a session's agent, and no turn path calls it yet, so a turn on an `acp`
profile stops with the stub upstream's error.
