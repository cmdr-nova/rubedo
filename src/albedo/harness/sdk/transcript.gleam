import albedo/clock
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A durable transcript item and the daemon time when it was accepted.
/// Legacy rows have no timestamp; unknown time is never reconstructed.
/// `thought_ms` is how long the model thought before a response, kept on its
/// first item that shows the thinking. `phase` labels completed assistant text.
pub type Entry {
  Entry(
    input: types.Input,
    timestamp: Option(Int),
    provider: Option(String),
    thought_ms: Option(Int),
    source: Option(SourceRef),
    phase: Option(String),
    stamped: Bool,
  )
}

/// The timestamp this entry displays inside a model request. Rows written
/// before stamping stay unstamped (`None`) so upgrading never mutates earlier
/// prefixes or invalidates existing caches.
pub fn model_timestamp(entry: Entry) -> Option(Int) {
  case entry.stamped {
    True -> entry.timestamp
    False -> None
  }
}

/// A durable position in one session's append-only transcript. Forks copy
/// payloads into new rows, so their references belong to the new session.
pub type SourceRef {
  SourceRef(session: String, seq: Int)
}

pub type SourcedEntry {
  SourcedEntry(source: SourceRef, entry: Entry)
}

/// A transcript row that swaps every earlier image whose payload hashes to
/// `source` for `image`, a copy scaled to a provider's edge. Readers that
/// only show rows see `note`, a user note that tells the model about it.
pub type ImageFit {
  ImageFit(note: String, source: String, image: types.Image)
}

/// Compaction boundaries include daemon notes, mail, and image fit notes.
pub fn row_class(input: types.Input) -> String {
  case input {
    types.User(_) | types.UserImage(_, _) -> "user"
    _ -> "other"
  }
}

/// Model arguments may be incomplete JSON. History exposes invalid arguments
/// as a string; valid values use the same encoding for facets and exact content.
pub fn argument_json(raw: String) -> json.Json {
  json.parse(raw, decode.dynamic)
  |> result.map(types.encode_value)
  |> result.unwrap(json.string(raw))
}

/// Captured append boundary shared by metadata and range reads.
pub type Snapshot {
  Snapshot(session: String, upper: Int, continuation_upper: Int)
}

/// User-row coverage measured against one captured boundary.
/// `covered_user` is the newest user row at or before the covered one.
pub type SourceStats {
  SourceStats(covered_user: Option(Int), uncovered: Bool, uncovered_users: Int)
}

/// Continue a bounded chronological scan, or stop before its next page.
pub type FoldStep(a) {
  Continue(a)
  Stop(a)
}

/// One original upload, or the position from which a bounded scan can resume.
pub type UploadedImage {
  ImageFound(types.Image)
  ImageBefore(Int)
}

/// Format `input` with its durable UTC timestamp for a model request. Assistant
/// and native replay items stay untouched so models do not echo timestamps or
/// invalidate provider signatures; legacy rows without a timestamp stay as-is.
pub fn stamp(input: types.Input, at: Option(Int)) -> types.Input {
  case at {
    None -> input
    Some(milliseconds) -> {
      let header = "[" <> clock.utc_iso(milliseconds) <> "]"
      case input {
        types.User(text) -> types.User(header <> "\n" <> text)
        types.UserImage(text, images) ->
          types.UserImage(header <> "\n" <> text, images)
        types.ToolOutput(id, output, images) ->
          types.ToolOutput(
            id,
            case output {
              "" -> header
              _ -> header <> "\n" <> output
            },
            images,
          )
        types.Assistant(_) | types.Replay(_) -> input
      }
    }
  }
}

/// Remove a leading `[YYYY-MM-DDTHH:MM:SSZ]\n` header added by `stamp`.
pub fn unstamp_text(text: String) -> String {
  case string.split_once(text, "]\n") {
    Ok(#("[" <> iso, body)) ->
      case clock.parse_rfc3339(iso) {
        Ok(_) -> body
        Error(Nil) -> text
      }
    _ -> text
  }
}
