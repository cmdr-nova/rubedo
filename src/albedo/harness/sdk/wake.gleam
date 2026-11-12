//// Submission of a completed tool's notice through the session's registered
//// admission operation. Busy is retryable; unavailable is a terminal failure.

pub type Outcome {
  Delivered
  Busy
  Unavailable(reason: String)
}

/// Submit a completed tool notice to the session's registered admission
/// operation. `origin` names its source, `display` is transcript text, and
/// `text` is model-visible content. Retry `Busy`; treat `Unavailable` as terminal.
@external(erlang, "albedo_wakes", "deliver")
pub fn deliver(
  session: String,
  origin: String,
  display: String,
  text: String,
) -> Outcome
