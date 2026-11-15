//// Reconfigure a session's extensions without losing its prompt or namespace.

import albedo/composition/selection
import albedo/observation/bus
import albedo/observation/events as view
import albedo/runtime
import albedo/runtime/state as runtime_state
import albedo/session/session_history
import albedo/session/session_namespace
import albedo/session/session_prompt
import albedo/session/session_state
import albedo/session/turn
import albedo_sdk/extension
import gleam/list
import gleam/option.{type Option, None, Some}

pub fn change(
  state: session_state.State(message),
  change: selection.Change,
) -> #(session_state.State(message), Result(List(extension.Summary), String)) {
  let #(state, outcome) =
    apply(state, "extensions reloaded", True, fn() {
      runtime.apply_change(state.host, state.info.id, state.info.cwd, change)
    })
  case outcome {
    Error(reason) -> #(state, Error(reason))
    Ok(_) -> #(state, runtime.extension_summaries(state.host, state.info.id))
  }
}

pub type Reloaded {
  Reloaded(loaded_revision: Option(String), warnings: List(String))
}

/// Apply saved choices. The runtime reports the actual surviving kernel even
/// when replacement failed after shutting down the previous namespace.
pub fn reload(
  state: session_state.State(message),
  reason: String,
) -> #(session_state.State(message), Result(Reloaded, String)) {
  apply(state, reason, True, fn() {
    runtime.apply_desired(state.host, state.info.id, state.info.cwd)
  })
}

/// Identity switches use the current prompt immediately, not an old prompt pin.
pub fn refresh_persona(
  state: session_state.State(message),
) -> session_state.State(message) {
  let #(state, result) =
    apply(state, "persona changed", False, fn() {
      runtime.apply_desired(state.host, state.info.id, state.info.cwd)
    })
  case result {
    Ok(_) -> state
    Error(reason) ->
      session_state.emit(
        state,
        view.error("persona saved, but its runtime reload failed: " <> reason),
      )
  }
}

fn apply(
  state: session_state.State(message),
  reason: String,
  retain_prompt: Bool,
  run: fn() -> runtime_state.Application,
) -> #(session_state.State(message), Result(Reloaded, String)) {
  case turn.running(state.activity) != None || state.booting != None {
    True -> #(state, Error("session must be idle to reload"))
    False -> {
      let previous = case retain_prompt {
        True -> runtime.peek_prompt(state.host, state.info.id)
        False -> None
      }
      let previous_tools =
        option.map(session_state.composition(state), runtime.tools)
      case run() {
        runtime_state.ApplyFailed(kernel, error) -> {
          let state =
            session_state.State(
              ..state,
              kernel: kernel,
              released: None,
              prepared: None,
              context: session_state.unprepared(),
            )
          #(reloaded(state), Error(error))
        }
        runtime_state.Applied(kernel, tools, loaded_revision, runtime_warnings) -> {
          let state = case kernel {
            Some(kernel) ->
              session_namespace.adopt(
                state,
                kernel,
                session_history.held(state.history),
              )
            None -> state
          }
          let state =
            // A composition kept without a kernel predates this reload.
            session_state.State(
              ..state,
              kernel: kernel,
              released: None,
              prepared: None,
              context: session_state.unprepared(),
            )
          let #(state, warnings) = case previous_tools, kernel {
            None, Some(_) -> #(
              session_prompt.reset_prompt_cache(state, reason),
              [],
            )
            Some(old), _ if old != tools -> {
              let state = session_prompt.reset_prompt_cache(state, reason)
              case session_prompt.record_capability_change(state, reason) {
                Ok(state) -> #(state, [])
                Error(error) -> #(state, [
                  "reloaded, but the capability notice could not be saved: "
                  <> error,
                ])
              }
            }
            _, _ ->
              case session_prompt.pin_changed_prompt(state, previous) {
                Ok(#(state, detail)) -> #(
                  session_state.emit(
                    state,
                    view.note("daemon", reason <> detail),
                  ),
                  [],
                )
                Error(error) -> #(
                  session_prompt.reset_prompt_cache(state, reason),
                  [
                    "reloaded, but the capability notice could not be saved: "
                    <> error,
                  ],
                )
              }
          }
          let state = session_prompt.remember_prompt_with(state, tools)
          #(
            reloaded(state),
            Ok(Reloaded(
              loaded_revision,
              list.append(warnings, runtime_warnings),
            )),
          )
        }
      }
    }
  }
}

pub fn refresh_requested(
  state: session_state.State(message),
  reason: String,
) -> session_state.State(message) {
  case reload(state, reason) {
    #(state, Ok(_)) -> state
    #(state, Error(error)) ->
      session_state.emit(
        state,
        view.error(reason <> ", but the reload failed: " <> error),
      )
  }
}

fn reloaded(
  state: session_state.State(message),
) -> session_state.State(message) {
  let base = "/sessions/" <> state.info.id
  bus.invalidate(
    [
      base,
      base <> "/configuration",
      base <> "/catalog",
      base <> "/context",
    ],
    [state.info.id],
    False,
  )
  state
  |> session_state.invalidate(view.StaleSession, base)
  |> session_state.invalidate(view.StaleSettings, base <> "/configuration")
  |> session_state.invalidate(view.StaleCatalog, base <> "/catalog")
  |> session_state.invalidate(view.StaleContext, base <> "/context")
}
