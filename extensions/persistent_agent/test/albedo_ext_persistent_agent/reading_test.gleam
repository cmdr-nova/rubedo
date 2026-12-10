//// Which stretches are remembered as reading: long tool outputs that hold
//// half a stretch, never short ones or conversation.

import albedo_ext_persistent_agent/reading
import albedo_model as types
import albedo_property
import gleam/list
import qcheck

fn item() -> qcheck.Generator(#(types.Input, Int)) {
  qcheck.tuple2(
    qcheck.from_generators(qcheck.return(types.User("u")), [
      qcheck.return(types.Assistant("a")),
      qcheck.return(types.ToolOutput("c", "o", [])),
    ]),
    qcheck.bounded_int(0, 3 * reading.long_output),
  )
}

pub fn reading_is_long_outputs_holding_half_the_stretch_test() -> Nil {
  use #(stretch, extra) <- albedo_property.run(
    300,
    qcheck.tuple2(qcheck.list_from(item()), item()),
  )
  let read = reading.mostly(stretch)
  let more = list.append(stretch, [extra])
  // More conversation or a short output never turns talk into reading, and a
  // long output never turns reading into talk.
  assert case extra {
    #(types.ToolOutput(..), tokens) if tokens >= reading.long_output ->
      !read || reading.mostly(more)
    _ -> !reading.mostly(more) || read
  }
  // Without a long output there is nothing read.
  let long =
    list.any(stretch, fn(item) {
      case item {
        #(types.ToolOutput(..), tokens) -> tokens >= reading.long_output
        _ -> False
      }
    })
  assert long || !read
}

pub fn one_long_output_beside_less_talk_is_reading_test() -> Nil {
  let long = #(types.ToolOutput("c", "o", []), reading.long_output)
  assert reading.mostly([#(types.User("u"), 100), long])
  assert !reading.mostly([
    #(types.User("u"), reading.long_output + 1),
    long,
  ])
  assert !reading.mostly([
    #(types.ToolOutput("c", "o", []), reading.long_output - 1),
  ])
  assert !reading.mostly([])
}
