//// The live preview of a streaming Python call (`observation/tool_progress`).

import albedo/observation/tool_progress
import gleam/int
import gleam/list
import gleam/option.{Some}

/// With 32 calls already generating, a further call that starts running was
/// published but not tracked, so a client attaching later never saw it while
/// live subscribers kept its row.
pub fn a_running_call_past_the_limit_stays_tracked_test() -> Nil {
  let projection =
    list.fold(list.repeat(Nil, 32), #(tool_progress.new(), 0), fn(acc, _) {
      let #(projection, index) = acc
      let update =
        tool_progress.update(
          projection,
          generation: "g",
          run_id: "r",
          step: 1,
          attempt: 1,
          output_index: index,
          incoming_name: "python",
          fragment: "{\"code\":\"print(" <> int.to_string(index) <> ")",
        )
      #(update.projection, index + 1)
    }).0
  let update =
    tool_progress.running(
      projection,
      generation: "g",
      run_id: "r",
      step: 1,
      attempt: 1,
      output_index: 32,
      tool_call_id: "call-32",
      name: "python",
    )
  let assert Some(published) = update.snapshot
  assert tool_progress.snapshots(update.projection) == [published]
  // The 32 generating previews it displaced are cleared, as on overflow.
  assert update.invalidates_progress
  assert !tool_progress.enabled(update.projection)
}
