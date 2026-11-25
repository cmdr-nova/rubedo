import albedo_model as types
import albedo_openai
import albedo_openai/stream
import albedo_sse as sse
import gleam/option.{type Option, None, Some}
import gleam/string_tree

const cyber_risk_message =
  "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. If you’re doing authorized security work that requires more cyber permissive safeguards, apply for Daybreak access via https://platform.openai.com/settings/organization/status-and-access before retrying."

fn send(
  protocol: types.Protocol,
  event: String,
  data: String,
) -> Result(#(stream.State, List(types.Event), Option(types.Turn)), types.Error) {
  stream.feed(stream.new(protocol), sse.Event(event, data))
}

pub fn responses_cybersecurity_risk_event_is_content_refused_test() -> Nil {
  let payload =
    "{\"type\":\"response.failed\",\"response\":{\"error\":{\"type\":\"invalid_request_error\",\"message\":\""
    <> cyber_risk_message
    <> "\"}}}"
  assert send(types.Responses, "response.failed", payload)
    == Error(types.Refused(
      types.ContentRefused(Some("cybersecurity_risk")),
      None,
      cyber_risk_message,
    ))
}

pub fn chat_cybersecurity_risk_event_is_content_refused_test() -> Nil {
  let payload =
    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\""
    <> cyber_risk_message
    <> "\"}}"
  assert send(types.ChatCompletions, "", payload)
    == Error(types.Refused(
      types.ContentRefused(Some("cybersecurity_risk")),
      None,
      cyber_risk_message,
    ))
}

pub fn openai_http_400_cybersecurity_risk_is_content_refused_test() -> Nil {
  let assert Ok(exchange) =
    albedo_openai.encode_request(
      albedo_openai.client(types.Responses, "https://api.openai.com/v1", "k"),
      albedo_openai.request("gpt-6.2-sol", [types.User("hi")]),
      fn(_, _) { Ok(string_tree.from_string("{}")) },
    )
  let body =
    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\""
    <> cyber_risk_message
    <> "\"}}"
  assert exchange.refusal(400, body)
    == types.Refused(
      types.ContentRefused(Some("cybersecurity_risk")),
      Some(400),
      cyber_risk_message,
    )
}

pub fn unrelated_openai_invalid_request_stays_rejected_test() -> Nil {
  let assert Ok(exchange) =
    albedo_openai.encode_request(
      albedo_openai.client(types.Responses, "https://api.openai.com/v1", "k"),
      albedo_openai.request("gpt-6.2-sol", [types.User("hi")]),
      fn(_, _) { Ok(string_tree.from_string("{}")) },
    )
  let body =
    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"unsupported parameter\"}}"
  assert exchange.refusal(400, body)
    == types.Refused(types.Rejected, Some(400), "unsupported parameter")
}
