//// Opt-in admission measurements; disabled runtimes retain no samples.

import albedo/harness/runtime/state as runtime_state

@external(erlang, "albedo_runtime_measurement", "sample")
pub fn sample(state: a) -> Nil

@external(erlang, "albedo_runtime_measurement", "started")
pub fn started(ticket: a, request: b) -> Nil

@external(erlang, "albedo_runtime_measurement", "finished")
pub fn finished(ticket: a, outcome: String) -> Nil

/// Worker completion describes its result, rather than merely its arrival.
pub fn outcome(message: runtime_state.Message) -> String {
  case message {
    runtime_state.Stopped(_, _, Ok(_))
    | runtime_state.SpareStopped(_, _, Ok(_)) -> "confirmed_stop"
    runtime_state.Stopped(_, _, Error(_))
    | runtime_state.SpareStopped(_, _, Error(_)) -> "failed_stop"
    runtime_state.Composed(_, _, Error(_))
    | runtime_state.Booted(_, _, Error(_))
    | runtime_state.Recomposed(_, _, _, Error(_), _)
    | runtime_state.UpgradedKernel(_, _, _, Error(_), _)
    | runtime_state.Reattached(_, _, _, Error(_), _)
    | runtime_state.SpareReady(_, Error(_))
    | runtime_state.Observed(_, _, _, _, Error(_), _, _) -> "error"
    runtime_state.Observed(
      _,
      _,
      _,
      _,
      _,
      _,
      runtime_state.CompositionResult(Error(_)),
    )
    | runtime_state.Observed(
        _,
        _,
        _,
        _,
        _,
        _,
        runtime_state.CatalogResult(Error(_)),
      ) -> "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadRejected(_)) ->
      "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadUncertain(_)) ->
      "uncertain"
    _ -> "success"
  }
}
