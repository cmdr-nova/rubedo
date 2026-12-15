# ACP agents

Run a session's turns through an external coding agent that speaks the Agent
Client Protocol (ACP) over its stdio, such as Google's `agy acp`.

The `acp` extension is on by default. The agent keeps its own sign-in, and
Albedo holds no key or account for it. When the agent is not signed in, Albedo
asks it to sign you in, and `agy` then opens its sign-in in a browser on the
machine the daemon runs on. On a machine with no browser, run
`agy login --no-browser` in a terminal there instead.

The agent runs each turn of a session on the profile. Albedo keeps the session:
its transcript, its python kernel, its inbox. The agent reaches Albedo's python
tool over MCP, and with `agy` it has no other tool.

## Add an agent profile

In the terminal, open `/accounts` and choose **Coding agent**, then
**Antigravity CLI** or **ACP agent**. In the web client, open settings, then
**providers**, and choose **Coding agent**.

1. Name the setup, or keep the name it suggests.
2. Check the form. **Antigravity CLI** is filled in already. **ACP agent** needs
   the command that starts your agent. The environment and the fallback are
   optional. The environment takes `KEY=value` or `KEY=$VAR`, which reads `VAR`
   from the daemon's environment.
3. Press Ctrl+S, or **continue** in the web client. Albedo starts the agent and
   asks it which models it has. This sends no prompt and uses no model quota.
4. If the agent is not signed in, finish the sign-in in the browser it opened.
   The screen says so while it waits, for up to five minutes. Esc, or **back**,
   gives up.
5. Pick the model new sessions start with. An agent that has no model setting
   lists none, and you type the id of a model it runs.

If the agent cannot be asked, the form stays open and says why, with the command
to run by hand. Both clients list a saved setup under **advanced**, where its
**agent** form edits it.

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
- **`flavor`** is `antigravity` for `agy`. Leave it out for any other agent.
- **`fallback`** names another profile of yours, which must be an ordinary
  provider profile. Titles and side questions use it, with its own model.
  Without one a session on the profile gets no generated title, and a side
  question fails.

Two more fields are optional and only written by hand. No form asks for them,
and saving a form keeps them:

- **`mode`** sets the agent's own permission mode for its own tools, such as
  `default`, `accept-edits`, `auto` or `plan` for `agy`. Without it the agent
  keeps its own. With `agy` Albedo replaces the agent's tools with its python
  tool, so the mode changes little there.
- **`models`** lists model ids for the picker to show while the agent cannot be
  asked for its own, for example while it is signed out.

## Choose a model and reasoning effort

Albedo asks the agent which models it has when you set the profile up, and again
whenever it has no list for the profile, such as after you changed its command.
The model picker (`/model`, or the picker under the composer in the web client)
lists the agent's own models under the names it gives them, and each model
offers the thinking levels the agent listed for it. Albedo remembers the list
for the profile across restarts. Opening the picker never starts a sign-in.
While the agent is signed out the picker lists the profile's `models`, if you
wrote any.

Reasoning effort is `low`, `medium`, `high`, or `xhigh`, which the agent takes
as its thinking level. Leave effort on automatic to keep the agent's own level.

## What a session on an agent profile does

- The first turn starts the agent and opens a conversation in it. If the agent
  is not signed in, the turn asks it to sign you in, says so in the session, and
  goes on once you finished in the browser. Stopping the turn gives the sign-in
  up. Later turns use the same process and conversation. A session that already
  has history gives it to a new conversation ahead of the first prompt, as text
  with the pictures and clips the agent takes.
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

1. Install the Antigravity CLI. Albedo holds no Google credential: `agy` keeps
   its own sign-in.
2. Add a **Coding agent** setup for **Antigravity CLI**, as
   [above](#add-an-agent-profile), sign in when `agy` opens its page, and pick
   its model.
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
