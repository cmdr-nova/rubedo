//// Parent-requested model changes, applied only between provider requests.

import albedo/daemon/conversation
import albedo/daemon/mail
import albedo/daemon/refusal
import albedo/daemon/session_configure
import albedo/daemon/session_history
import albedo/daemon/session_state
import albedo/daemon/turn
import albedo/daemon/usage
import albedo/harness/loop
import albedo/harness/runtime
import albedo/harness/sdk/letter as mail_value
import albedo/harness/sdk/note
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn queue(
  state: session_state.State(message),
  caller: String,
  provider: String,
  model: String,
) -> #(session_state.State(message), Result(Bool, String)) {
  case session_configure.validate_switch(state, model, provider) {
    Error(error) -> #(state, Error(refusal.explain(error)))
    Ok(_) -> {
      let pending = session_state.PendingSwitch(caller, provider, model)
      let state = session_state.State(..state, pending_switch: Some(pending))
      case turn.running(state.activity) != None || state.booting != None {
        True -> {
          let _ =
            conversation.save_pending_switch(
              runtime.ledger(state.host),
              state.info.id,
              caller,
              provider,
              model,
            )
          #(state, Ok(True))
        }
        False -> {
          let #(state, applied) = apply(state, pending)
          let _ =
            conversation.clear_pending_switch(
              runtime.ledger(state.host),
              state.info.id,
            )
          #(
            session_state.State(..state, pending_switch: None),
            result.replace(applied, False),
          )
        }
      }
    }
  }
}

pub fn apply_pending(
  state: session_state.State(message),
) -> #(session_state.State(message), Option(loop.Selection)) {
  case state.pending_switch {
    None -> #(state, None)
    Some(pending) -> {
      let state = session_state.State(..state, pending_switch: None)
      let #(state, applied) = apply(state, pending)
      let _ =
        conversation.clear_pending_switch(
          runtime.ledger(state.host),
          state.info.id,
        )
      case applied {
        Ok(selection) -> #(state, Some(selection))
        Error(error) -> {
          // Posting is durable; dispatching must not call another actor here.
          let _ =
            mail.post(
              runtime.ledger(state.host),
              mail.new_id(),
              pending.caller,
              Some(state.info.id),
              "model switch",
              mail_value.Message,
              "Model switch to "
                <> pending.provider
                <> "/"
                <> pending.model
                <> " was not applied: "
                <> error
                <> ". The session kept its previous model.",
            )
          mail.waiting()
          #(state, None)
        }
      }
    }
  }
}

fn apply(
  state: session_state.State(message),
  pending: session_state.PendingSwitch,
) -> #(session_state.State(message), Result(loop.Selection, String)) {
  let prepared = {
    use #(loaded, provider, candidate) <- result.try(
      session_configure.validate_switch(state, pending.model, pending.provider)
      |> result.map_error(refusal.explain),
    )
    use upstream <- result.try(
      runtime.upstream(
        state.host,
        state.info.id,
        state.home,
        pending.provider,
        provider.extension,
        pending.model,
        provider.protocol,
        candidate.effort,
        False,
        None,
      )
      |> result.map_error(runtime.upstream_error_text),
    )
    use inputs <- result.try(session_history.projected_entries(
      loaded.history,
      pending.provider,
      provider.protocol,
    ))
    Ok(#(loaded, upstream, inputs))
  }
  case prepared {
    Error(error) -> #(state, Error(error))
    Ok(#(loaded, upstream, inputs)) -> {
      let text =
        note.wrap(
          "model switched",
          "Your parent switched this session from "
            <> state.info.provider
            <> "/"
            <> state.info.model
            <> " to "
            <> pending.provider
            <> "/"
            <> pending.model
            <> "; continue the task.",
        )
      let timestamp = usage.now()
      let #(changed, outcome) =
        session_configure.change(
          loaded,
          session_configure.SwitchModel(
            pending.model,
            pending.provider,
            text,
            timestamp,
          ),
        )
      case outcome {
        Error(error) -> #(state, Error(refusal.explain(error)))
        Ok(saved) -> {
          let changed =
            session_history.remember(changed, [types.User(text)], timestamp)
          let changed = case turn.running(changed.activity) {
            None -> changed
            Some(_) -> session_state.State(..changed, history: None)
          }
          #(
            changed,
            Ok(
              loop.Selection(
                saved.model,
                upstream.resolved_effort,
                saved.provider_profile,
                upstream,
                [
                  transcript.Entry(
                    types.User(text),
                    Some(timestamp),
                    None,
                    None,
                    None,
                    None,
                    True,
                  ),
                  ..inputs
                ],
              ),
            ),
          )
        }
      }
    }
  }
}
