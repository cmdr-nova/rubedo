import albedo_anthropic/thread
import albedo_model as types
import gleam/option.{Some}

pub fn continuation_without_an_assistant_creates_with_the_full_history_test() -> Nil {
  let mode = Some(types.ContinueThread("msg_previous"))
  let messages = ["latest", "first"]
  assert thread.select(mode, messages, fn(role) { role == "assistant" })
    == #(Some(types.StartThread), ["first", "latest"])
}
