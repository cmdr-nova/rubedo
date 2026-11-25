import albedo_anthropic/refusal
import albedo_model.{Refused} as types
import gleam/dynamic
import gleam/option.{None, Some}

pub fn anthropic_prompt_too_long_400_is_context_too_long_test() -> Nil {
  let message = "prompt is too long: 1001599 tokens > 1000000 maximum"
  let body =
    "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\""
    <> message
    <> "\"}}"
  assert refusal.http(400, body)
    == Refused(types.ContextTooLong, Some(400), message)
}

pub fn anthropic_prompt_too_long_stream_event_is_context_too_long_test() -> Nil {
  let message = "prompt is too long: 8738519 tokens > 1000000 maximum"
  let event =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("error")),
      #(
        dynamic.string("error"),
        dynamic.properties([
          #(dynamic.string("type"), dynamic.string("invalid_request_error")),
          #(dynamic.string("message"), dynamic.string(message)),
        ]),
      ),
    ])
  assert refusal.event(event) == Refused(types.ContextTooLong, None, message)
}

pub fn other_invalid_request_errors_stay_rejected_test() -> Nil {
  let body =
    "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"messages.3.content.37.image.source.file_id: At least one of the image dimensions exceed max allowed size\"}}"
  let assert Refused(types.Rejected, Some(400), _) = refusal.http(400, body)
  Nil
}
