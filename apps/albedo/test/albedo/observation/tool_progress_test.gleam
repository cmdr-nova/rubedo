//// The live code preview decodes JSON `\u` escapes itself. JSON allows only
//// four hex digits there, so a signed escape must stop the preview instead of
//// showing a character the final arguments will not contain.

import albedo/kernel/tool as cell_tool
import albedo/observation/tool_progress
import gleam/option.{type Option, None, Some}

fn preview(fragment: String) -> Option(#(Int, String)) {
  let update =
    tool_progress.update(
      tool_progress.new(),
      generation: "g",
      run_id: "r",
      step: 0,
      attempt: 0,
      output_index: 0,
      incoming_name: cell_tool.name,
      fragment:,
    )
  let assert Some(snapshot) = update.snapshot
  snapshot.code
}

pub fn signed_unicode_escape_stops_the_preview_test() -> Nil {
  assert preview("{\"code\":\"\\u0041") == Some(#(0, "A"))
  assert preview("{\"code\":\"\\u+041") == None
}
