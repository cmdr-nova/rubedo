//// What a turn's rows become for an agent: prompt blocks, and the earlier
//// conversation as text. A dropped row here is context the agent never
//// sees; a picture sent to an agent that takes none fails its prompt.

import albedo/acp_client/prompt
import albedo/acp_client/wire
import albedo_model as types
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn picture() -> types.Image {
  let assert Ok(image) = types.image("image/png", "AAAA", 1, 1, 3)
  image
}

fn call(id: String, name: String, arguments: String) -> types.Input {
  let assert Ok(item) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string(id)),
        #("name", json.string(name)),
        #("arguments", json.string(arguments)),
      ]),
    )
  types.Replay(item)
}

pub fn a_turn_opens_with_what_was_said_and_shown_test() -> Nil {
  let inputs = [
    types.User("first"),
    types.UserImage("look", [picture()]),
    types.UserImage("", [picture()]),
    // Rows only a model's own request carries are not a prompt.
    types.Assistant("mine"),
    types.ToolOutput("c", "out", []),
  ]
  assert prompt.blocks(inputs, True)
    == [
      wire.Text("first"),
      wire.Text("look"),
      wire.Image("image/png", json.string("AAAA")),
      wire.Image("image/png", json.string("AAAA")),
    ]
  // An agent that takes no pictures is told one was there.
  let assert [wire.Text("first"), wire.Text("look"), wire.Text(named), _] =
    prompt.blocks(inputs, False)
  assert string.contains(named, "image/png")
}

pub fn the_earlier_conversation_reads_in_order_with_its_calls_test() -> Nil {
  let assert Some(text) =
    prompt.history([
      types.User("add them"),
      types.Assistant("on it"),
      call("c1", "python", "{\"code\":\"1+1\"}"),
      types.ToolOutput("c1", "2", [picture()]),
      types.UserImage("and this", [picture(), picture()]),
    ])
  let assert [_, body, _] = string.split(text, "earlier-conversation>")
  let marks = [
    "add them",
    "on it",
    "python",
    "{\"code\":\"1+1\"}",
    "c1]\n2",
    "and this",
  ]
  // Every row is there, in the order it happened.
  let positions =
    list.map(marks, fn(mark) {
      let assert Ok(#(before, _)) = string.split_once(body, mark)
      string.code_unit_size(before)
    })
  assert positions == list.sort(positions, by: int.compare)
  assert string.contains(body, "1 attachments not shown")
  assert string.contains(body, "2 attachments not shown")
}

pub fn a_session_with_nothing_said_has_no_earlier_conversation_test() -> Nil {
  assert prompt.history([]) == None
}

pub fn what_was_recorded_since_reads_in_order_test() -> Nil {
  assert prompt.since([]) == None
  // A row with nothing to read says nothing here either.
  assert prompt.since([types.Assistant("")]) == None
  let assert Some(text) =
    prompt.since([
      types.ToolOutput("c9", "interrupted", []),
      types.User("the person ran: ls"),
    ])
  let assert [_, body, _] = string.split(text, "since-your-last-turn>")
  let assert Ok(#(first, _)) = string.split_once(body, "the person ran: ls")
  assert string.contains(first, "c9]\ninterrupted")
}

pub fn a_summary_of_rows_is_asked_with_all_it_needs_test() -> Nil {
  let asked =
    prompt.summary("RULES", Some("TASK"), Some("SO FAR"), ["row one", "row two"])
  let marks = ["RULES", "SO FAR", "row one", "row two", "TASK", "plain text"]
  let positions =
    list.map(marks, fn(mark) {
      let assert Ok(#(before, _)) = string.split_once(asked, mark)
      string.code_unit_size(before)
    })
  assert positions == list.sort(positions, by: int.compare)
  // Without a summary so far or a task, neither is named.
  let plain = prompt.summary("RULES", None, None, ["row"])
  assert !string.contains(plain, "previous-summary")
  assert string.contains(plain, "<history>\nrow\n</history>")
}

pub fn what_leads_a_prompt_comes_before_it_test() -> Nil {
  let own = [wire.Text("now")]
  assert prompt.led(None, None, own) == own
  let assert [wire.Text(instructions), wire.Text("EARLIER"), wire.Text("now")] =
    prompt.led(Some("RULES"), Some("EARLIER"), own)
  assert string.contains(instructions, "RULES")
}
