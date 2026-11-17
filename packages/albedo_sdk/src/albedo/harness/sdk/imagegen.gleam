//// Provider-neutral image generation. Drivers perform exactly one request;
//// callers must not retry or fall back after an uncertain outcome.

import gleam/option.{type Option}

pub type Image {
  Image(mime_type: String, data: String)
}

pub type Request {
  Request(
    prompt: String,
    references: List(Image),
    transparent: Bool,
    session: String,
    profile: String,
    call_id: String,
  )
}

pub type Output {
  Output(
    data: String,
    mime_type: String,
    request_id: Option(String),
    generation_id: Option(String),
  )
}

pub type Provider {
  Provider(
    name: String,
    label: String,
    /// Runs in a cancellable worker. Own sockets/resources in that worker;
    /// any child owning resources must terminate when the worker dies.
    /// Submit once only: never retry or fall back to another billed service.
    generate: fn(Request) -> Result(Output, String),
  )
}
