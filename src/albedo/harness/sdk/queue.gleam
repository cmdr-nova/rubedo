//// What a session's queue shows of each input waiting in its inbox, for
//// extensions that present or manage it (`command.QueueRead`).

import albedo/harness/sdk/http_api
import albedo/harness/sdk/letter
import gleam/json
import gleam/option.{type Option}

pub type Item {
  Item(
    /// The inbox row's id; a person's input shares it with its receipt.
    id: String,
    /// The stored kind: `chat`, `task`, `webhook`, `event`, `note`, ...
    kind: String,
    /// Who submitted it, as the transcript names the source: `chat`, `mail`,
    /// `event`, `job`, a note's origin, ...
    source: String,
    /// How the queue names its sender: an agent's name, a hook's, "you".
    from: String,
    /// The sending session, for a letter from an agent.
    sender: Option(String),
    /// `steer`, `wait`, `alone` or `next_turn` (`turn.delivery_name`).
    delivery: letter.Delivery,
    /// What people see of it, cut to a bounded preview.
    text: String,
    text_truncated: Bool,
    /// A person's typed message that `text` holds whole, with nothing an edit
    /// from the queue would lose: no images, files, pasted text or skills.
    editable: Bool,
    images: List(Image),
    files: List(File),
    created_at: Int,
    position: Int,
    /// Hand-offs that failed, and why the last one did.
    attempts: Int,
    last_error: Option(String),
  )
}

pub type Image {
  Image(mime_type: String, width: Int, height: Int, bytes: Int)
}

pub type File {
  File(name: String, bytes: Int)
}

/// The queue page the mail extension serves, which a session names in an
/// `extension` invalidation when what waits in it changes.
pub fn url(session: String) -> String {
  "/extensions/mail/sessions/" <> session <> "/queue"
}

/// `created_at` as the wire's RFC 3339 timestamp.
pub fn item_json(item: Item) -> json.Json {
  json.object([
    #("id", json.string(item.id)),
    #("kind", json.string(item.kind)),
    #("source", json.string(item.source)),
    #("from", json.string(item.from)),
    #("sender_session_id", json.nullable(item.sender, json.string)),
    #("delivery", json.string(letter.delivery_name(item.delivery))),
    #("text", json.string(item.text)),
    #("text_truncated", json.bool(item.text_truncated)),
    #("editable", json.bool(item.editable)),
    #(
      "images",
      json.array(item.images, fn(image) {
        json.object([
          #("mime_type", json.string(image.mime_type)),
          #("width", json.int(image.width)),
          #("height", json.int(image.height)),
          #("bytes", json.int(image.bytes)),
        ])
      }),
    ),
    #(
      "files",
      json.array(item.files, fn(file) {
        json.object([
          #("name", json.string(file.name)),
          #("bytes", json.int(file.bytes)),
        ])
      }),
    ),
    #("created_at", json.string(http_api.timestamp(item.created_at))),
    #("position", json.int(item.position)),
    #("attempts", json.int(item.attempts)),
    #("last_error", json.nullable(item.last_error, json.string)),
  ])
}
