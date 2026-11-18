//// Notes the daemon tells the model, stored as user messages. The origin rides
//// in the tag the model reads. A reader asks the row's kind
//// (`transcript.Note`), not this tag.

import albedo_bytes/scalars
import gleam/string

/// `text` as a note from `origin`. Some producers frame their own text as an
/// untagged note, which keeps its frame.
pub fn wrap(origin: String, text: String) -> String {
  case framed(text) {
    True -> text
    False -> open(origin) <> text <> close
  }
}

/// Whether `text` is a note `wrap` wrote for `origin`. Compaction strategies
/// see only the text of the inputs they fold, so they ask this of it.
pub fn is_from(origin: String, text: String) -> Bool {
  string.starts_with(text, open(origin)) && string.ends_with(text, close)
}

pub fn body(origin: String, text: String) -> Result(String, Nil) {
  case is_from(origin, text) {
    True -> {
      let start = scalars.length(open(origin))
      Ok(scalars.slice(
        text,
        start,
        scalars.length(text) - start - scalars.length(close),
      ))
    }
    False -> Error(Nil)
  }
}

fn framed(text: String) -> Bool {
  string.starts_with(text, "<system-note") && string.ends_with(text, close)
}

fn open(origin: String) -> String {
  "<system-note origin=\""
  <> origin |> string.replace("\"", "'") |> string.replace(">", ")")
  <> "\">"
}

const close = "</system-note>"
