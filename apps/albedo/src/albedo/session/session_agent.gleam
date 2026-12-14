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
import albedo/history/conversation
import albedo/kernel/result_view
import albedo/model_loop/loop.{type Failure, RunFailed}
import albedo/model_loop/tool_step.{type ToolStep}
import albedo/observation/stream_trace
import albedo/runtime
import albedo/session/session_history
import albedo/session/session_provider.{type AgentChoice, AgentChoice}
import albedo/session/session_state.{type State}
import albedo/session/turn
import albedo/storage/agent_conversations.{Context}
import albedo/storage/requests
import albedo_env
import albedo_env/log
import albedo_model as types
import albedo_sdk/context_block
import albedo_sdk/profiles
import albedo_sdk/transcript
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The session's keeper, started when it has none or the one it had died.
/// Call it from the session actor, which the keeper ends with.
pub fn keeper(state: State(message)) -> #(State(message), Keeper) {
  let kept = keeper.living(state.agent, process.self())
  #(session_state.State(..state, agent: Some(kept)), kept)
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
    /// Reads the session's settings again where a model's request would be
    /// built (`session_run`'s `refresh_fn`).
    refresh: fn() -> Result(loop.Refresh, String),
    /// Asks the `Prompted` hooks about the turn's newest message: what they
    /// add for the agent to read after it, or None when one blocked it
    /// (`loop.prompt_hooks`).
    prompted: fn(String) -> Result(Option(List(types.Input)), String),
    /// Asks the `Stopping` hooks as the agent ends an answer, having held
    /// the turn this many times: what they add (`loop.stop_hooks`).
    stopping: fn(String, Int) -> Result(List(types.Input), String),
    /// Whether a cell ended the turn without a reply, and how to clear that
    /// (`turn.quieted`, `turn.unquiet`).
    quieted: fn() -> Bool,
    unquiet: fn() -> Nil,
    /// Takes what joins the turn at a step: `session_run.drain_fn`.
    drain_steering: fn(Bool) -> Result(turn.Joined, String),
    /// Told what the agent was sent, as it is sent.
    sent: fn(List(types.Input)) -> Nil,
  )
}

/// How an agent's turn ended without failing.
pub type Ended {
  /// The agent finished it.
  Done(answer: Option(String))
  /// A model switch took the session to a profile this agent does not run.
  /// The model loop goes on from `selection`, at `step`: 0 before the turn
  /// asked its `Prompted` hooks, 1 after.
  Native(selection: loop.Selection, step: Int)
}

/// Runs the turn to its end in the calling worker. `upper` is the
/// transcript's newest seq right after the turn's opening commit.
pub fn run(turn: Turn, upper: Int) -> Result(Ended, Failure) {
  // The session's settings are read where a model's first request would be
  // built: a switch its parent queued applies before the agent hears of
  // the turn.
  use refreshed <- result.try(turn.refresh() |> result.map_error(RunFailed))
  case refreshed {
    loop.Switched(selection) if selection.profile != turn.profile ->
      Ok(Native(selection, 0))
    loop.Switched(selection) ->
      hooked(
        Turn(
          ..turn,
          choice: AgentChoice(
            ..turn.choice,
            model: selection.model,
            effort: selection.effort,
          ),
        ),
        upper,
      )
    loop.Unchanged | loop.Reloaded(_) -> hooked(turn, upper)
  }
}

fn hooked(turn: Turn, upper: Int) -> Result(Ended, Failure) {
  // The hooks hear the turn's newest message before the agent does. A
  // block ends the turn there, with the message kept in the transcript.
  use added <- result.try(case list.last(turn.inputs) {
    Ok(types.User(text)) | Ok(types.UserImage(text, _)) ->
      turn.prompted(text) |> result.map_error(RunFailed)
    _ -> Ok(Some([]))
  })
  case added {
    None -> Ok(Done(None))
    Some(added) -> converse(turn, upper, added)
  }
}

/// What a request boundary inside the turn found. A switch that leaves the
/// agent's profile is put on `left` for whoever goes on with the turn.
fn boundary(
  turn: Turn,
  left: Subject(loop.Selection),
) -> Result(driver.Boundary, String) {
  use refreshed <- result.map(turn.refresh())
  case refreshed {
    loop.Switched(selection) if selection.profile == turn.profile ->
      driver.Reset([#("model", selection.model)], case selection.inputs {
        [transcript.Entry(input: types.User(note), ..), ..] -> Some(note)
        _ -> None
      })
    loop.Switched(selection) -> {
      process.send(left, selection)
      driver.Gone
    }
    loop.Unchanged | loop.Reloaded(_) -> driver.Steady
  }
}

/// The turn, once its hooks let it start: `added` is what they gave the
/// agent to read after the turn's own rows.
fn converse(
  turn: Turn,
  upper: Int,
  added: List(types.Input),
) -> Result(Ended, Failure) {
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
  use earlier <- result.try(
    lead(turn, opened, instructions, upper) |> result.map_error(RunFailed),
  )
  case prompt.blocks(list.append(turn.inputs, added), opened.about.pictures) {
    [] -> Error(RunFailed("the turn opened with nothing to send its agent"))
    said -> {
      turn.sent(turn.inputs)
      let left = process.new_subject()
      let ended =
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
            taken: fn() { keeper.told(turn.keeper) },
            recorded: fn(asked_ms, answered_ms, used) {
              request(turn, asked_ms, answered_ms, used)
            },
            context: fn(used, size) {
              keeper.reported(turn.keeper, Context(used, size))
            },
            permit: driver.allow_once,
            refresh: fn() { boundary(turn, left) },
            stopping: turn.stopping,
            quieted: turn.quieted,
            unquiet: turn.unquiet,
            drain_steering: fn(riders) {
              use #(at, joined) <- result.map(turn.drain_steering(riders))
              turn.sent(list.map(joined, fn(row) { row.0 }))
              #(at, joined)
            },
          ),
        )
      settle(turn)
      case ended, process.receive(left, 0) {
        Ok(driver.Finished(answer)), _ -> Ok(Done(answer))
        Ok(driver.Left), Ok(selection) -> Ok(Native(selection, 1))
        Ok(driver.Left), Error(Nil) ->
          Error(RunFailed("the session left its agent mid-turn"))
        Error(failure), _ -> Error(failure)
      }
    }
  }
}

/// Says how far the transcript went when the turn left the conversation:
/// the agent wrote or was sent every row the turn committed.
fn settle(turn: Turn) -> Nil {
  case
    conversation.committed_snapshot(
      runtime.ledger(turn.tools.host),
      turn.session,
    )
  {
    Ok(boundary) -> keeper.caught_up(turn.keeper, boundary.upper)
    Error(_) -> Nil
  }
}

/// The provider an agent's request rows name: what ran, in place of a
/// protocol and an endpoint.
fn provider(choice: AgentChoice) -> String {
  "acp:" <> choice.executable
}

/// Records one prompt the agent answered as a provider request of the turn,
/// with the tokens the agent reported and no price, since an agent names
/// none. Answers the row's id, or None when it could not be written.
fn request(
  turn: Turn,
  asked_ms: Int,
  answered_ms: Int,
  used: types.Usage,
) -> Option(Int) {
  let recorded =
    requests.record(
      runtime.ledger(turn.tools.host),
      requests.Call(
        session: turn.session,
        kind: requests.Turn,
        profile: turn.profile,
        provider: provider(turn.choice),
        account: None,
        model: turn.choice.model,
        effort: option.map(turn.choice.effort, types.effort_name),
        started_ms: asked_ms,
        finished_ms: answered_ms,
        outcome: requests.Completed,
        usage: Some(used),
        // Albedo built no request, so nothing here matches one it builds.
        prefix: requests.direct_prefix("", [], []),
        cache_marks: [],
        run_id: turn.tools.run_id,
        input_chain: "",
        streamed: stream_trace.Streamed(None, 0, 0, 0),
        reported: stream_trace.unreported,
        max_output_tokens: None,
        output_room: None,
      ),
    )
  case recorded {
    Ok(row) -> Some(row)
    Error(error) -> {
      log.warning(
        "agent request record failed for session "
        <> turn.session
        <> ": "
        <> error,
      )
      None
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

/// What goes ahead of the turn's own rows. A conversation that holds none
/// of the session's turns is given them, as the compaction strategy's saved
/// state makes of the history, without compacting. One that holds them is
/// given the rows written since it last read the transcript.
fn lead(
  turn: Turn,
  opened: keeper.Opened,
  instructions: String,
  upper: Int,
) -> Result(Option(String), String) {
  let host = turn.tools.host
  use read <- result.try(session_history.opening(
    runtime.ledger(host),
    turn.session,
    turn.profile,
    turn.protocol,
    upper,
    None,
    None,
  ))
  let before = without(read.entries, list.reverse(turn.inputs))
  case opened.fresh, opened.through {
    True, _ ->
      case request_inputs(list.reverse(before)) {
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
    False, Some(through) ->
      list.take_while(before, fn(entry) {
        case entry.source {
          Some(transcript.SourceRef(seq:, ..)) -> seq > through
          None -> False
        }
      })
      |> list.reverse
      |> request_inputs
      |> prompt.since
      |> Ok
    // A conversation saved before turns recorded how far it read.
    False, None -> Ok(None)
  }
}

/// `entries`, oldest first, as a request carries them.
fn request_inputs(entries: List(transcript.Entry)) -> List(types.Input) {
  result_view.request_entries(entries, result_view.fresh()).0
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
