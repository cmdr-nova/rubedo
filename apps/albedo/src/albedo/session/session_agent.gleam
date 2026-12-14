//// Turns run by the external agent a session's profile names. The session
//// actor keeps one agent per session (`keeper`), started at its first agent
//// turn and ended with the session, or when its profile stops naming that
//// agent. The turn itself runs in the turn's worker: it readies the agent,
//// gives a new conversation what the session already holds, and hands the
//// prompt to `driver.run`.

import albedo/acp_client/agent_file
import albedo/acp_client/connection
import albedo/acp_client/driver
import albedo/acp_client/keeper.{type Keeper}
import albedo/acp_client/options
import albedo/acp_client/prompt
import albedo/kernel/result_view
import albedo/model_loop/loop.{type Failure, RunFailed}
import albedo/model_loop/tool_step.{type ToolStep}
import albedo/runtime
import albedo/session/session_history
import albedo/session/session_provider.{type AgentChoice}
import albedo/session/session_state.{type State}
import albedo/storage/agent_conversations
import albedo_env
import albedo_env/log
import albedo_model as types
import albedo_sdk/context_block
import albedo_sdk/profiles
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The session's keeper, started when it has none. Call it from the session
/// actor, which the keeper ends with.
pub fn keeper(state: State(message)) -> #(State(message), Keeper) {
  case state.agent {
    Some(held) -> #(state, held)
    None -> {
      let started = keeper.start(process.self())
      #(session_state.State(..state, agent: Some(started)), started)
    }
  }
}

/// Ends the session's agent and forgets its conversation, for a session
/// whose profile changed: turns another profile ran are not in that
/// conversation, so coming back to the agent opens a new one from the
/// transcript.
pub fn release(state: State(message)) -> State(message) {
  case state.agent {
    Some(held) -> keeper.close(held)
    None -> Nil
  }
  case agent_conversations.forget(runtime.ledger(state.host), state.info.id) {
    Ok(Nil) -> Nil
    Error(why) ->
      log.warning(
        "session " <> state.info.id <> " kept its agent conversation: " <> why,
      )
  }
  session_state.State(..state, agent: None)
}

/// One agent turn, as its worker runs it.
pub type Turn {
  Turn(
    choice: AgentChoice,
    keeper: Keeper,
    /// The daemon's home, where generated agent definitions live.
    home: String,
    session: String,
    cwd: String,
    profile: String,
    protocol: types.Protocol,
    /// What opened the turn.
    inputs: List(types.Input),
    tools: ToolStep,
    drain_steering: fn() -> Result(#(Int, List(types.Input)), String),
    /// Told what the agent was sent, as it is sent.
    sent: fn(List(types.Input)) -> Nil,
  )
}

/// Runs the turn to its end in the calling worker. `upper` is the
/// transcript's newest seq right after the turn's opening commit.
pub fn run(turn: Turn, upper: Int) -> Result(Option(String), Failure) {
  let prepared = turn.tools.prepared
  let instructions = runtime.instructions(prepared)
  let context =
    runtime.context(prepared)
    |> list.map(context_block.render)
    |> string.join("\n\n")
  use #(arguments, system) <- result.try(
    launch(turn, instructions, context) |> result.map_error(RunFailed),
  )
  let choice = turn.choice
  let opened =
    keeper.open(
      turn.keeper,
      keeper.Spec(
        ledger: runtime.ledger(turn.tools.host),
        session: turn.session,
        profile: turn.profile,
        launch: connection.Launch(
          choice.executable,
          arguments,
          choice.environment,
          turn.cwd,
        ),
        system:,
        wanted: options.wanted(
          choice.model,
          option.map(choice.effort, types.effort_name),
          choice.mode,
        ),
      ),
    )
  use opened <- result.try(case opened {
    Ok(opened) -> Ok(opened)
    Error(keeper.Stopped) -> Error(RunFailed("cancelled"))
    Error(keeper.Failed(why)) -> Error(RunFailed(why))
  })
  use earlier <- result.try(case opened.fresh {
    True -> earlier(turn, instructions, upper) |> result.map_error(RunFailed)
    False -> Ok(None)
  })
  case prompt.blocks(turn.inputs, opened.about.pictures) {
    [] -> Error(RunFailed("the turn opened with nothing to send its agent"))
    said -> {
      keeper.told(turn.keeper)
      turn.sent(turn.inputs)
      driver.run(
        driver.AgentTurn(
          agent: opened.agent,
          conversation: opened.conversation,
          token: opened.token,
          server: agent_file.server,
          model: choice.model,
          pictures: opened.about.pictures,
          prompt: prompt.led(opened.unsaid, earlier, said),
          tools: turn.tools,
          permit: driver.allow_once,
          drain_steering: fn() {
            use #(at, inputs) <- result.map(turn.drain_steering())
            turn.sent(inputs)
            #(at, inputs)
          },
        ),
      )
    }
  }
}

/// The agent's arguments and the system text its conversation is opened
/// with. Antigravity reads albedo's instructions from a generated agent
/// definition named on its command line, which leaves only the session's
/// context blocks to say; any other agent is told all of it.
fn launch(
  turn: Turn,
  instructions: String,
  context: String,
) -> Result(#(List(String), String), String) {
  case turn.choice.flavor {
    profiles.GenericAgent ->
      Ok(#(
        turn.choice.arguments,
        [instructions, agent_file.tool_note(False), context]
          |> list.filter(fn(part) { part != "" })
          |> string.join("\n\n"),
      ))
    profiles.Antigravity -> {
      let definition = agent_file.definition(instructions)
      use home <- result.try(
        albedo_env.lookup("HOME")
        |> option.to_result(
          "HOME is not set, so Antigravity's agent manifest could not be found",
        ),
      )
      use _ <- result.map(agent_file.install(
        turn.home <> "/acp/agents",
        home <> "/.gemini/config/agents.json",
        definition,
      ))
      #(
        list.append(turn.choice.arguments, ["--agent", definition.name]),
        context,
      )
    }
  }
}

/// The session's turns before this one, as text for a conversation that
/// holds none of them: what the compaction strategy's saved state makes of
/// the history, without compacting. None for a session that had none.
fn earlier(
  turn: Turn,
  instructions: String,
  upper: Int,
) -> Result(Option(String), String) {
  let host = turn.tools.host
  use opened <- result.try(session_history.opening(
    runtime.ledger(host),
    turn.session,
    turn.profile,
    turn.protocol,
    upper,
    None,
    None,
  ))
  let before =
    without(opened.entries, list.reverse(turn.inputs)) |> list.reverse
  case result_view.request_entries(before, result_view.fresh()).0 {
    [] -> Ok(None)
    history ->
      runtime.project_view_scoped(
        host,
        turn.tools.prepared,
        turn.choice.model,
        types.protocol_name(turn.protocol) <> "::" <> turn.choice.model,
        None,
        instructions,
        history,
        None,
        None,
      )
      |> result.map(fn(view) { prompt.history(view.inputs) })
  }
}

/// `newest_first` without the turn's own opening rows at its head.
fn without(
  newest_first: List(transcript.Entry),
  opening: List(types.Input),
) -> List(transcript.Entry) {
  case newest_first, opening {
    [row, ..rows], [opened, ..rest] ->
      case said(row.input) == said(opened) {
        True -> without(rows, rest)
        False -> newest_first
      }
    _, _ -> newest_first
  }
}

/// What a person's row says, which is what a stored row and the input it
/// was written from share: a stored picture reads its bytes elsewhere.
fn said(input: types.Input) -> Option(String) {
  case input {
    types.User(text) | types.UserImage(text, _) -> Some(text)
    types.Assistant(_) | types.ToolOutput(..) | types.Replay(_) -> None
  }
}
