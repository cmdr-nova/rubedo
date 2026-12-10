//// Whether a stretch was mostly reading. Asked for an ordinary memory of a
//// stretch spent reading a long document, the writer drifts into the
//// document's own voice or flattens into an abstract of it, so such a
//// stretch is asked for as the reader's own account instead.

import albedo_model as types
import gleam/list

/// A tool output this long is something read rather than said.
pub const long_output = 2000

/// Whether tool outputs of at least `long_output` tokens hold at least half
/// of a stretch's tokens, given each input with its tokens.
pub fn mostly(sized: List(#(types.Input, Int))) -> Bool {
  let #(read, total) =
    list.fold(sized, #(0, 0), fn(acc, item) {
      let read = case item {
        #(types.ToolOutput(..), tokens) if tokens >= long_output -> tokens
        _ -> 0
      }
      #(acc.0 + read, acc.1 + item.1)
    })
  total > 0 && read * 2 >= total
}
