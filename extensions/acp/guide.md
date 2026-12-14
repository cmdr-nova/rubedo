# ACP agents

Run a session's turns through an external coding agent that speaks the Agent
Client Protocol (ACP) over its stdio, such as Google's `agy acp`.

The `acp` extension is on by default. The agent signs in by itself. For `agy`,
run `agy login` once in a terminal.

The agent runs each turn of a session on the profile. Albedo keeps the session:
its transcript, its python kernel, its inbox. The agent reaches Albedo's python
tool over MCP, and with `agy` it has no other tool.

## Add an agent profile

In the terminal, open `/accounts` and choose **Coding agent**, then
**Antigravity CLI** or **ACP agent**. Name the setup, fill in the form, press
Ctrl+S, and pick the model new sessions start with. In the web client, open
settings, then **providers**, and choose **Coding agent**. Both list a saved
setup under **advanced**, where its **agent** form edits it.

The form holds the fields below. Its environment takes `KEY=value` or
`KEY=$VAR`, which reads `VAR` from the daemon's environment.

The same profile in `providers` in `config.json` in the Albedo home:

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
- **`models`** lists the model ids the picker offers before the agent has run.
  Without it the picker has no list for the profile until the agent's first
  turn.
- **`fallback`** names another profile of yours, which must be an ordinary
  provider profile. Titles and side questions use it, with its own model.
  Without one a session on the profile gets no generated title, and a side
  question fails.

## Choose a model and reasoning effort

An agent says which models it has when it opens its first conversation. From
then on the model picker (`/model`, or the picker under the composer in the web
client) lists the agent's own models under the names it gives them, and each
model offers the thinking levels the agent listed for it. Albedo remembers the
list for the profile across restarts. Before the first turn the picker lists the
profile's `models`.

Reasoning effort is `low`, `medium`, `high`, or `xhigh`, which the agent takes
as its thinking level. Leave effort on automatic to keep the agent's own level.

## What a session on an agent profile does

- The first turn starts the agent and opens a conversation in it. Later turns
  use the same process and conversation. A session that already has history
  gives it to a new conversation ahead of the first prompt, as text with the
  pictures and clips the agent takes.
- The agent is ended when the session unloads or closes. Its next turn starts
  the agent again and resumes the conversation when the agent can.
- Changing the session's model or effort changes the agent's options at the next
  turn. Changing its profile ends the agent's conversation. A parent's switch to
  another agent's profile that arrives while a turn runs applies when the turn
  ends.
- A message sent while the agent works steers it, as it steers a model. A note
  or a finished job that arrives meanwhile is read with the next python result.
- A cell that calls `end_turn()` ends the turn without a reply.
- Pictures reach the agent's model from a message or a cell. Audio and video do
  too on a Gemini model that `agy` runs. Other models and agents are sent a note
  naming the attachment.
- Stop cancels the agent's turn and keeps the agent.
- A turn that a daemon restart interrupted stays interrupted. Send a message to
  go on.
- Hooks run around the turn and its python calls, as for a model's turn.
- The session's compaction strategy folds its history. When the agent reports
  its conversation over the strategy's trigger, or on `/compact`, the agent
  writes the summary and the next prompt opens a new conversation that starts
  from it. `/compact-at` sets the window. Without it the agent's own window
  counts. A fold that fails leaves the conversation in use and is tried again
  once the conversation has grown.
- A rewind that keeps a summary has the agent write it, in a conversation of its
  own.
- Requests show the tokens the agent reported, with no cost. The context
  inspector shows what a new conversation would be handed and the size the agent
  reports.
- Cache warming does nothing for the session.

With `flavor: "antigravity"` Albedo writes its instructions for the session as a
custom agent under `acp/agents` in the Albedo home and lists that folder once in
`~/.gemini/config/agents.json`. `agy` then runs with Albedo's prompt in place of
its own.

## Coming from the Antigravity extension

Albedo used to reach Gemini through an `antigravity` extension that signed in as
Google's Antigravity IDE. Google acts against that sign-in, so the extension is
gone, and `agy` takes its place:

1. Install the Antigravity CLI and run `agy login` once in a terminal. Albedo
   does not sign in for it and holds no Google credential.
2. Add a **Coding agent** setup for **Antigravity CLI**, as
   [above](#add-an-agent-profile), and pick its model.
3. Move a session with `/model`, which lists the new profile's models.

A profile saved for the old extension stays in `config.json` and its sign-in in
`creds.json`. Albedo changes neither. A session on such a profile is told to
choose another one when it is sent a message, and the profile can be deleted
under **advanced** once nothing uses it.

What differs from the old extension:

- `agy` runs its own loop and tools. Albedo gives it the session's instructions
  and its python tool, and stores what it reports.
- Model ids are `agy`'s, such as `gemini-4-hydrogen`, without a `-high` or
  `-medium` ending. The thinking level is the session's reasoning effort.
- Usage shows the tokens `agy` reports and no cost, and there is no quota
  reading for the Google account.
- Web search through the Google account is no longer a search provider.
