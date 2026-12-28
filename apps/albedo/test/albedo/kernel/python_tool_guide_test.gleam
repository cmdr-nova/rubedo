//// The python tool's prompt names each on-demand guide and carries none of
//// them, so a guide edited into the prompt again, or one dropped, fails here.
//// The kernel side (cells.guide returning each text word for word) is checked
//// by test/harness/cells/cells_guide_test.py.

import albedo/kernel/commands/python_tool
import gleam/list
import gleam/string

pub fn guides_stay_out_of_the_prompt_test() -> Nil {
  assert string.contains(python_tool.instructions, "cells.guide(topic)")
  [
    #("cells", python_tool.cells_guide),
    #("media", python_tool.media_guide),
    #("shell", python_tool.shell_guide),
  ]
  |> list.each(fn(guide) {
    let #(topic, text) = guide
    assert text != ""
    assert string.contains(python_tool.instructions, "'" <> topic <> "'")
    assert !string.contains(python_tool.instructions, text)
  })
}
