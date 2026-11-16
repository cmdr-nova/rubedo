import albedo/harness/sdk/note
import albedo/harness/sdk/skills/catalog.{type Load, Load} as skills
import albedo_clock
import albedo_model as types
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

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

/// What a user-role transcript row is, recorded when the row is written. A
/// reader decides from it, never from the text the model reads.
pub type Kind {
  /// Words a person or an agent said. `shown` is what people read when it
  /// differs from the model's text: the line a skill activation was typed as,
  /// or the message without the note appended to it.
  Said(shown: Option(String))
  /// The kernel's notice. It steers the model and shows nothing.
  Notice
  /// A note from the daemon or an extension; `body` is what people read.
  Note(origin: String, body: String)
  /// A letter, event or webhook delivery from another agent or outside.
  Letter
  /// A person's slash activation of a skill: `line` is what they typed, and
  /// the model reads the activation's instructions instead.
  Activation(line: String, skill: Load)
}

/// A note from `origin`: the input the model reads, wrapped in its tag, and
/// the kind of row that records it.
pub fn note_row(origin: String, body: String) -> #(types.Input, Kind) {
  #(types.User(note.wrap(origin, body)), Note(origin, body))
}

/// The kind `kind` is stored as.
pub fn kind_json(kind: Kind) -> String {
  case kind {
    Said(shown) ->
      json.object([
        #("kind", json.string("said")),
        #("shown", json.nullable(shown, json.string)),
      ])
    Notice -> json.object([#("kind", json.string("notice"))])
    Note(origin, body) ->
      json.object([
        #("kind", json.string("note")),
        #("origin", json.string(origin)),
        #("body", json.string(body)),
      ])
    Letter -> json.object([#("kind", json.string("letter"))])
    Activation(line, skill) ->
      json.object([
        #("kind", json.string("activation")),
        #("line", json.string(line)),
        #("skill", skills.load_json(skill)),
      ])
  }
  |> json.to_string
}

/// The kind stored as `text`, or `Error(Nil)` for text this daemon did not
/// write.
pub fn parse_kind(text: String) -> Result(Kind, Nil) {
  json.parse(text, kind_decoder()) |> result.replace_error(Nil)
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use kind <- decode.field("kind", decode.string)
  case kind {
    "said" -> {
      use shown <- decode.optional_field(
        "shown",
        None,
        decode.optional(decode.string),
      )
      decode.success(Said(shown))
    }
    "notice" -> decode.success(Notice)
    "note" -> {
      use origin <- decode.field("origin", decode.string)
      use body <- decode.field("body", decode.string)
      decode.success(Note(origin, body))
    }
    "letter" -> decode.success(Letter)
    "activation" -> {
      use line <- decode.field("line", decode.string)
      use skill <- decode.field("skill", {
        use name <- decode.field("name", decode.string)
        use scope <- decode.field("scope", decode.string)
        use source <- decode.field("source", decode.string)
        decode.success(Load(
          name,
          skills.parse_scope(scope) |> result.unwrap(skills.User),
          source,
        ))
      })
      decode.success(Activation(line, skill))
    }
    _ -> decode.failure(Said(None), "Kind")
  }
}

/// What people read for a row of `kind` whose model text is `text`; a
/// notice shows nothing.
pub fn shown(kind: Kind, text: String) -> Option(String) {
  case kind {
    Said(shown) -> Some(option.unwrap(shown, text))
    Note(_, body) -> Some(body)
    Letter -> Some(text)
    Activation(line, _) -> Some(line)
    Notice -> None
  }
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
      let header = "[" <> albedo_clock.utc_iso(milliseconds) <> "]"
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
