//// The session's queue as a page: everything waiting in its inbox, in the
//// order the session will read it, with actions to drop an input, move it
//// to the front, or clear the queue. The session owns the queue; this only
//// reads and edits it through its command bridge.

import albedo/harness/sdk/client_api
import albedo/harness/sdk/command
import albedo/harness/sdk/extension
import albedo/harness/sdk/http_api as api
import albedo/harness/sdk/letter
import albedo/harness/sdk/mail
import albedo/harness/sdk/queue
import gleam/bool
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

/// The most rows a page shows, the page schema's bound; the summary counts
/// the rest.
pub const shown = 200

/// `/queue`: the page.
pub fn operation() -> client_api.Operation {
  client_api.Operation(
    ..client_api.operation_defaults(
      "readQueue",
      Get,
      "/extensions/mail/sessions/{session_id}/queue",
      200,
    ),
    path: [#("session_id", client_api.Session("/id"))],
  )
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(api.parameters(req, []))
  case req.method, path {
    Get, ["sessions", id, "queue"] -> page(daemon, id)
    Delete, ["sessions", id, "queue"] -> {
      use _ <- result.try(api.empty_body(req))
      use ids <- result.try(ids(daemon, id))
      use _ <- result.try(drop(daemon, id, ids))
      page(daemon, id)
    }
    Delete, ["sessions", id, "queue", item] -> {
      use _ <- result.try(api.empty_body(req))
      use item <- result.try(segment(item))
      use dropped <- result.try(drop(daemon, id, [item]))
      case dropped {
        [] -> Error(not_queued())
        _ -> page(daemon, id)
      }
    }
    Post, ["sessions", id, "queue", item, "first"] -> {
      use item <- result.try(segment(item))
      use _ <- result.try(arrange(daemon, id, [item]))
      page(daemon, id)
    }
    Put, ["sessions", id, "queue", "order"] -> {
      use ids <- result.try(
        api.body(req, ["ids"], {
          use ids <- decode.field(
            "ids",
            decode.list(api.bounded_string(512, True)),
          )
          decode.success(ids)
        }),
      )
      use <- bool.guard(
        list.length(ids) > mail.pending_limit,
        Error(api.invalid("too many ids")),
      )
      use _ <- result.try(arrange(daemon, id, ids))
      page(daemon, id)
    }
    _, ["sessions", _, "queue", ..] ->
      Error(api.Failure(405, "method_not_allowed", "unsupported queue method"))
    _, _ -> Error(api.Failure(404, "not_found", "queue resource not found"))
  }
}

fn segment(value: String) -> Result(String, api.Failure) {
  uri.percent_decode(value)
  |> result.replace_error(api.invalid("queue item id is not valid"))
}

fn not_queued() -> api.Failure {
  api.Failure(
    404,
    "queue_item_not_found",
    "nothing with that id waits in the queue",
  )
}

fn failure(error: command.StateError) -> api.Failure {
  case error {
    command.SessionUnavailable ->
      api.Failure(404, "session_not_found", "session was not found")
    _ -> api.Failure(503, "queue_unavailable", command.state_error_text(error))
  }
}

/// The bridge answers JSON; a list of ids comes back out of it.
fn strings(
  value: json.Json,
  decoder: decode.Decoder(List(String)),
) -> Result(List(String), api.Failure) {
  json.parse(json.to_string(value), decoder)
  |> result.replace_error(api.Failure(
    500,
    "queue_unreadable",
    "queue unreadable",
  ))
}

fn ids(
  daemon: extension.Daemon,
  session: String,
) -> Result(List(String), api.Failure) {
  daemon.session_state(session).state(
    command.QueueRead(mail.pending_limit, fn(items, _) {
      json.array(items, fn(item: queue.Item) { json.string(item.id) })
    }),
  )
  |> result.map_error(failure)
  |> result.try(strings(_, decode.list(decode.string)))
}

fn drop(
  daemon: extension.Daemon,
  session: String,
  ids: List(String),
) -> Result(List(String), api.Failure) {
  daemon.session_state(session).state(command.QueueDrop(ids))
  |> result.map_error(failure)
  |> result.try(strings(
    _,
    decode.field("dropped", decode.list(decode.string), decode.success),
  ))
}

fn arrange(
  daemon: extension.Daemon,
  session: String,
  ids: List(String),
) -> Result(Nil, api.Failure) {
  daemon.session_state(session).state(command.QueueArrange(ids))
  |> result.replace(Nil)
  |> result.map_error(failure)
}

fn page(
  daemon: extension.Daemon,
  session: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use actions <- result.try(
    actions(session)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  daemon.session_state(session).state(
    command.QueueRead(shown, fn(items, total) {
      json.object([
        #("items", json.array(items, queue.item_json)),
        #("total", json.int(total)),
        #("limit", json.int(mail.pending_limit)),
        #("page", descriptor(actions, items, total)),
      ])
    }),
  )
  |> result.map(api.reply(200, _))
  |> result.map_error(failure)
}

fn descriptor(
  actions: client_api.Actions,
  items: List(queue.Item),
  total: Int,
) -> json.Json {
  client_api.page(client_api.Page(
    title: "queue",
    summary: case total {
      1 -> "1 input waiting"
      count -> int.to_string(count) <> " inputs waiting"
    }
      <> case total > shown {
      True -> ", the first " <> int.to_string(shown) <> " shown"
      False -> ""
    },
    empty_state: "nothing is waiting",
    glance: None,
    actions: actions,
    rows: list.map(items, fn(item) {
      client_api.PageRow(
        id: item.id,
        text: item.from <> " · " <> first_line(item.text),
        badge: Some(delivery_label(item.delivery)),
        tone: case item.last_error {
          Some(_) -> "warning"
          None ->
            case item.delivery {
              letter.NextTurn -> "muted"
              _ -> "plain"
            }
        },
        detail: Some(detail(item)),
        resource: json.null(),
      )
    }),
  ))
}

fn first_line(text: String) -> String {
  case string.split_once(text, "\n") {
    Ok(#(line, _)) -> line <> " …"
    Error(_) -> text
  }
}

fn delivery_label(delivery: letter.Delivery) -> String {
  case delivery {
    letter.Steer -> "next step"
    letter.AfterTurn -> "after the turn"
    letter.Alone -> "its own turn"
    _ -> "with the next turn"
  }
}

fn detail(item: queue.Item) -> String {
  let carried = case item.images, item.files {
    [], [] -> ""
    images, files ->
      "\n"
      <> string.join(
        list.flatten([
          case images {
            [] -> []
            _ -> [int.to_string(list.length(images)) <> " image(s)"]
          },
          list.map(files, fn(file) { file.name }),
        ]),
        ", ",
      )
  }
  let failed = case item.last_error {
    Some(error) -> "\nlast hand-off failed: " <> error
    None -> ""
  }
  item.kind <> " from " <> item.from <> "\n\n" <> item.text <> carried <> failed
}

fn actions(session: String) -> Result(client_api.Actions, String) {
  let base = "/extensions/mail/sessions/{session_id}/queue"
  let session = #("session_id", client_api.Literal(json.string(session)))
  let item = #("item_id", client_api.Row("/id"))
  client_api.actions([
    client_api.Action(
      id: "drop",
      label: "drop",
      keyboard_hint: "ctrl+x",
      confirmation: Some("take this out of the queue?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "dropQueued",
          Delete,
          base <> "/{item_id}",
          200,
        ),
        path: [session, item],
      ),
    ),
    client_api.Action(
      id: "first",
      label: "move to the front",
      keyboard_hint: "ctrl+t",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "moveQueuedFirst",
          Post,
          base <> "/{item_id}/first",
          200,
        ),
        path: [session, item],
      ),
    ),
    client_api.Action(
      id: "clear",
      label: "clear the queue",
      keyboard_hint: "",
      confirmation: Some("drop everything waiting in the queue?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults("clearQueue", Delete, base, 200),
        path: [session],
      ),
    ),
  ])
}
