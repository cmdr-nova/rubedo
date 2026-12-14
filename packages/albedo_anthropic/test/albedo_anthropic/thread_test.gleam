import albedo_anthropic/thread
import albedo_model as types
import gleam/option.{None, Some}

pub fn continuation_without_an_assistant_creates_with_the_full_history_test() -> Nil {
  let mode = Some(types.ContinueThread("msg_previous"))
  let messages = ["latest", "first"]
  assert thread.select(mode, messages, fn(role) { role == "assistant" })
    == #(Some(types.StartThread), ["first", "latest"])
}

pub fn a_refused_create_does_not_repeat_if_requested_mode_was_continue_test() -> Nil {
  let mode = Some(types.ContinueThread("msg_previous"))
  let assert Error(types.InvalidRequest("plain request refused")) =
    thread.exchange(mode, fn(mode) {
      case mode {
        Some(types.ContinueThread(_)) -> Ok(#(Some(types.StartThread), None))
        Some(types.StartThread) ->
          Error(types.InvalidRequest("unexpected second create"))
        None -> Error(types.InvalidRequest("plain request refused"))
      }
    })
  Nil
}

pub fn only_a_reply_to_a_threaded_request_names_a_thread_test() -> Nil {
  let answered =
    types.Turn(Some("msg_1"), [], [], None, types.Complete, None, [], None)
  let mode = Some(types.StartThread)
  let assert Ok(turn) =
    thread.exchange(mode, fn(mode) {
      case mode {
        Some(_) -> Ok(#(mode, None))
        None -> Ok(#(None, Some(answered)))
      }
    })
  assert turn == answered
  let assert Ok(turn) =
    thread.exchange(mode, fn(mode) { Ok(#(mode, Some(answered))) })
  assert turn.thread == Some("msg_1")
}
