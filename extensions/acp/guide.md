# ACP agents

Run a session's turns through an external coding agent that speaks the Agent
Client Protocol (ACP) over its stdio, such as Google's `agy acp`.

The `acp` extension is on by default. The agent signs in by itself. For `agy`,
run `agy login` once in a terminal.

This build reads and checks an agent profile but does not start the agent yet. A
turn on the profile stops with an error that says so.

## Add an agent profile

Add a profile to `providers` in `config.json` in the Albedo home:

```json
{
  "providers": {
    "agy": {
      "extension": "acp",
      "model": "gemini-4-neon",
      "protocol": "responses",
      "agent": {
        "command": ["agy", "acp"],
        "flavor": "antigravity",
        "models": [
          "gemini-4-neon",
          "gemini-4-carbon",
          "gemini-4-hydrogen",
          "gemini-pro-orchestrator-neon",
          "gemini-pro-orchestrator",
          "gemini-pro-orchestrator-argon",
          "claude-opus-5-5",
          "claude-sonnet-5-5"
        ],
        "fallback": "claude"
      }
    }
  }
}
```

- **`command`** is required. Its first item is the program, a full path or a
  name on the daemon's `PATH`. The rest are its arguments.
- **`env`** adds variables to the agent's environment. A value is a string or
  `{ "env": "VAR" }`, which reads `VAR` from the daemon's environment when the
  agent starts. Write secrets as references. `config.json` is not a secret
  store.
- **`mode`** is the agent's mode, such as `default` or `plan` for `agy`. Without
  it the agent keeps its own.
- **`flavor`** is `antigravity` for `agy`. Leave it out for any other agent.
- **`models`** lists the model ids the agent offers, which the model picker then
  shows. Without it the profile offers only its own `model`.
- **`fallback`** names another profile of yours, which must be an ordinary
  provider profile. It is reserved for the model requests Albedo makes outside a
  turn, such as titles.

The settings pages do not edit `agent` yet. They keep it when you change the
profile's other fields.

## Choose a model and reasoning effort

Pick any model the profile lists. Reasoning effort is `low`, `medium`, `high`,
or `xhigh`, which the agent takes as its thinking level. Leave effort on
automatic to keep the agent's own level.
