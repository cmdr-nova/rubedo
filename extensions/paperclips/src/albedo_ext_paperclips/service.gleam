import albedo_ext_paperclips/ledger
import albedo_ext_paperclips/notifications
import albedo_ext_paperclips/presentation
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Patch, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> api.Failure(404, "not_found", "paperclip not found")
    ledger.Conflict ->
      api.Failure(412, "precondition_failed", "paperclip changed")
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

const max_int64 = 9_223_372_036_854_775_807

fn identifier(text: String) -> Result(Int, api.Failure) {
  case int.parse(text) {
    Ok(id) if id > 0 && id <= max_int64 -> Ok(id)
    _ -> Error(api.invalid("invalid paperclip id"))
  }
}

pub fn routes(_daemon: extension.Daemon) -> List(api.Route(extension.Daemon)) {
  [
    api.Route(
      method: Get,
      path: [api.Lit("items")],
      representation: api.JsonRepresentation,
      query: api.Query(["limit", "next"]),
      body: api.EmptyBody,
      handle: list_items,
    ),
    api.Route(
      method: Post,
      path: [api.Lit("items")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: create_item,
    ),
    api.Route(
      method: Get,
      path: [api.Lit("items"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: get_item,
    ),
    api.Route(
      method: Patch,
      path: [api.Lit("items"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: patch_item,
    ),
    api.Route(
      method: Delete,
      path: [api.Lit("items"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: delete_item,
    ),
  ]
}

fn param_id(params: List(String)) -> Result(Int, api.Failure) {
  case params {
    [id] -> identifier(id)
    _ -> Error(api.invalid("invalid paperclip id"))
  }
}

fn list_items(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use limit <- result.try(api.limit_parameter(matched.query, 50, 200))
  use cursor <- result.try(api.page_cursor(
    daemon.home,
    matched.query,
    "paperclips",
  ))
  use before <- result.try(case cursor {
    None -> Ok(0)
    Some(token) -> identifier(token)
  })
  use items <- result.try(
    ledger.page(daemon.storage, before, limit) |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.session_labels(
      daemon.storage,
      items
        |> list.flat_map(fn(item) {
          option.values([item.session, item.resolved_by])
        })
        |> list.unique,
    )
    |> result.map_error(failure),
  )
  let supplied = list.length(items)
  let encoded = api.bounded_items(items, 350_000, 0, resource)
  let items = list.map(encoded, fn(item) { item.0 })
  let next =
    api.next_page(
      daemon.home,
      "paperclips",
      supplied == limit || list.length(items) < supplied,
      list.last(items) |> result.map(fn(item) { int.to_string(item.id) }),
    )
  use client_page <- result.try(
    descriptor(encoded, labels)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  Ok(api.reply(
    200,
    json.object([
      #("items", json.array(encoded, fn(item) { item.1 })),
      #("next", next),
      #("page", client_page),
    ]),
  ))
}

fn create_item(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use raw <- result.try(option.to_result(
    matched.body,
    api.invalid("request body is required"),
  ))
  use fields <- result.try(
    api.body_from(
      raw,
      ["topic", "title", "message", "suggestion", "session_id", "workspace"],
      {
        use topic <- decode.optional_field("topic", "other", decode.string)
        use title <- decode.optional_field("title", "", decode.string)
        use message <- decode.field("message", decode.string)
        use suggestion <- decode.optional_field("suggestion", "", decode.string)
        use session <- decode.optional_field(
          "session_id",
          None,
          decode.optional(decode.string),
        )
        use workspace <- decode.optional_field(
          "workspace",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(topic, title, message, suggestion, session, workspace))
      },
    ),
  )
  use topic <- result.try(
    ledger.parse_topic(fields.0) |> result.map_error(failure),
  )
  use item <- result.try(
    ledger.create(
      daemon.storage,
      case fields.5 {
        None -> ""
        Some(value) -> value
      },
      topic,
      fields.1,
      fields.2,
      fields.3,
      fields.4,
    )
    |> result.map_error(failure),
  )
  Ok(api.created(url(item.id), change(daemon, item, api.NotRequested)))
}

fn get_item(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use item <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  Ok(api.reply_with_etag(200, etag(item), value(item)))
}

fn patch_item(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use current <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, etag(current)))
  use raw <- result.try(option.to_result(
    matched.body,
    api.invalid("request body is required"),
  ))
  use fields <- result.try(
    api.body_from(raw, ["status", "reply", "resolution"], {
      use status <- decode.optional_field(
        "status",
        None,
        decode.map(decode.string, Some),
      )
      use reply <- decode.optional_field(
        "reply",
        None,
        decode.map(decode.string, Some),
      )
      use resolution <- decode.optional_field(
        "resolution",
        current.resolution,
        decode.string,
      )
      decode.success(#(status, reply, resolution))
    }),
  )
  use status <- result.try(case fields.0, fields.1 {
    Some("resolved"), None -> Ok(ledger.Resolved)
    Some("dismissed"), None -> Ok(ledger.Dismissed)
    Some("acknowledged"), _ | None, Some(_) -> Ok(ledger.Acknowledged)
    None, None -> Ok(current.status)
    _, _ ->
      Error(api.invalid("reply cannot accompany resolved or dismissed status"))
  })
  let reply = case fields.1 {
    None -> current.reply
    Some(reply) -> reply
  }
  use changed <- result.try(
    ledger.patch(
      daemon.storage,
      ledger.Vent(..current, status: status, reply: reply, resolution: fields.2),
    )
    |> result.map_error(failure),
  )
  let notification = case fields.1, current.session {
    None, _ -> api.NotRequested
    Some(reply), Some(_) ->
      case notifications.reply(daemon.storage, daemon.inbox, current, reply) {
        Ok(_) -> api.Queued
        Error(_) -> api.Failed("the session could not accept the reply")
      }
    Some(_), None -> api.Failed("the paperclip records no session to answer")
  }
  Ok(api.reply(200, change(daemon, changed, notification)))
}

fn delete_item(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use current <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, etag(current)))
  use _ <- result.try(
    ledger.delete_observed(daemon.storage, id, current.revision)
    |> result.map_error(failure),
  )
  daemon.invalidate([url(id), "/extensions/paperclips/items"], [], True)
  Ok(api.reply(
    200,
    json.object([
      #("id", json.string(int.to_string(id))),
      #("notification", api.notification(api.NotRequested)),
    ]),
  ))
}

fn url(id: Int) -> String {
  "/extensions/paperclips/items/" <> int.to_string(id)
}

fn etag(item: ledger.Vent) -> String {
  api.revision_etag("paperclip", item.id, item.revision)
}

fn value(item: ledger.Vent) -> json.Json {
  json.object([
    #("id", json.string(int.to_string(item.id))),
    #("topic", json.string(ledger.topic_name(item.topic))),
    #(
      "title",
      json.string(case item.title {
        "" -> api.content_preview(presentation.title(item), 1000)
        title -> title
      }),
    ),
    #("message", json.string(item.message)),
    #("suggestion", json.string(item.suggestion)),
    #("reply", json.string(item.reply)),
    #("status", json.string(ledger.status_name(item.status))),
    #("session_id", json.nullable(item.session, json.string)),
    #("workspace", case item.cwd {
      "" -> json.null()
      cwd -> json.string(cwd)
    }),
    #("created_at", json.string(item.created_at)),
    #("resolution", json.string(item.resolution)),
    #("resolving_session_id", json.nullable(item.resolved_by, json.string)),
    #("revision", json.string(int.to_string(item.revision))),
    #("updated_at", json.string(item.updated_at)),
  ])
}

fn resource(item: ledger.Vent) -> json.Json {
  api.resource(url(item.id), etag(item), value(item))
}

fn change(
  daemon: extension.Daemon,
  item: ledger.Vent,
  notification: api.Notification,
) -> json.Json {
  daemon.invalidate([url(item.id), "/extensions/paperclips/items"], [], True)
  json.object([
    #("resource", resource(item)),
    #("notification", api.notification(notification)),
  ])
}

fn descriptor(
  encoded: List(#(ledger.Vent, json.Json)),
  labels: dict.Dict(String, String),
) -> Result(json.Json, String) {
  let items = list.map(encoded, fn(item) { item.0 })
  use declared_actions <- result.try(client_api.actions(actions()))
  Ok(
    client_api.page(client_api.Page(
      title: "paperclips",
      summary: int.to_string(list.length(items)) <> " items",
      empty_state: "no paperclips",
      glance: Some(glance(items)),
      actions: declared_actions,
      rows: list.map(encoded, fn(entry) {
        let item = entry.0
        client_api.PageRow(
          id: int.to_string(item.id),
          text: api.content_preview(
            case item.title {
              "" -> item.message
              title -> title
            },
            1000,
          ),
          badge: Some(ledger.status_name(item.status)),
          tone: "plain",
          detail: Some(api.content_preview(
            presentation.detail(labels, item),
            4000,
          )),
          resource: entry.1,
        )
      }),
    )),
  )
}

fn actions() -> List(client_api.Action) {
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: [
        client_api.choice_field("topic", False, [
          "harness", "workflow", "bug", "user", "other",
        ]),
        client_api.text_field("title", False),
        client_api.text_field("message", True),
        client_api.text_field("suggestion", False),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "createPaperclips",
          Post,
          "/extensions/paperclips/items",
          201,
        ),
        body: client_api.form_body(["topic", "title", "message", "suggestion"]),
      ),
    ),
    client_api.Action(
      id: "reply",
      label: "reply",
      keyboard_hint: "ctrl+t",
      confirmation: None,
      fields: [
        client_api.Field(
          ..client_api.text_field("reply", True),
          default_binding: Some(client_api.Row("/resource/value/" <> "reply")),
        ),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchPaperclips",
          Patch,
          "/extensions/paperclips/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: client_api.form_body(["reply"]),
      ),
    ),
    client_api.Action(
      id: "acknowledge",
      label: "acknowledge",
      keyboard_hint: "ctrl+g",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchPaperclips",
          Patch,
          "/extensions/paperclips/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [#("/status", client_api.Literal(json.string("acknowledged")))],
      ),
    ),
    client_api.Action(
      id: "resolve",
      label: "resolve",
      keyboard_hint: "ctrl+y",
      confirmation: None,
      fields: [
        client_api.Field(
          ..client_api.text_field("resolution", False),
          default_binding: Some(client_api.Row(
            "/resource/value/" <> "resolution",
          )),
        ),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchPaperclips",
          Patch,
          "/extensions/paperclips/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [
          #("/status", client_api.Literal(json.string("resolved"))),
          ..client_api.form_body(["resolution"])
        ],
      ),
    ),
    client_api.Action(
      id: "dismiss",
      label: "dismiss",
      keyboard_hint: "ctrl+x",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchPaperclips",
          Patch,
          "/extensions/paperclips/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [#("/status", client_api.Literal(json.string("dismissed")))],
      ),
    ),
    client_api.Action(
      id: "delete",
      label: "delete",
      keyboard_hint: "ctrl+d",
      confirmation: Some("Delete this paperclip?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "deletePaperclips",
          Delete,
          "/extensions/paperclips/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
      ),
    ),
  ]
}

fn glance(items: List(ledger.Vent)) -> client_api.Glance {
  let rows =
    items
    |> list.filter(fn(item) { item.status == ledger.Open })
    |> list.take(12)
    |> list.map(fn(item) {
      client_api.PageRow(
        id: int.to_string(item.id),
        text: api.content_preview(
          case item.title {
            "" -> item.message
            title -> title
          },
          64,
        ),
        badge: Some(ledger.status_name(item.status)),
        tone: "plain",
        detail: None,
        resource: json.null(),
      )
    })
  client_api.Glance(
    extension: "paperclips",
    title: "paperclips",
    url: "/extensions/paperclips/items",
    rows: rows,
    data: None,
  )
}
