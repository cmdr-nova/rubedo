import albedo/harness/extensions/work/ledger as work
import albedo/harness/extensions/work/notifications
import albedo/harness/sdk/client_api
import albedo/harness/sdk/extension
import albedo/harness/sdk/http_api as api
import albedo/harness/sdk/page
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Patch, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

fn failure(error: work.Error) -> api.Failure {
  case error {
    work.Invalid("remove its sub-items first" as detail) ->
      api.Failure(409, "has_children", detail)
    work.Invalid(detail) -> api.invalid(detail)
    work.NotFound -> api.Failure(404, "not_found", "work item not found")
    work.Conflict ->
      api.Failure(412, "precondition_failed", "work item changed")
    work.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(
    api.parameters(req, case req.method, path {
      Get, ["items"] -> ["workspace", "limit", "next"]
      Delete, ["items", _] -> ["workspace", "notify_session_id"]
      _, _ -> ["workspace"]
    }),
  )
  use workspace <- result.try(
    list.key_find(query, "workspace")
    |> result.replace_error(api.invalid("workspace is required")),
  )
  use _ <- result.try(
    case workspace == "" || string.byte_size(workspace) > 4096 {
      True -> Error(api.invalid("invalid workspace"))
      False -> Ok(Nil)
    },
  )
  case req.method, path {
    Get, ["items"] -> {
      use limit <- result.try(api.integer_parameter(query, "limit", 50, 200))
      use _ <- result.try(case limit > 0 {
        True -> Ok(Nil)
        False -> Error(api.invalid("limit must be positive"))
      })
      use after <- result.try(after(query, workspace, daemon.home))
      use items <- result.try(
        work.list(daemon.storage, daemon.origins, workspace, after, limit)
        |> result.map_error(failure),
      )
      let supplied = list.length(items)
      let encoded = api.bounded_items(items, 350_000, 0, resource(_, workspace))
      let items = list.map(encoded, fn(item) { item.0 })
      let next =
        api.next_page(
          daemon.home,
          "work:" <> workspace,
          supplied == limit || list.length(items) < supplied,
          list.last(items) |> result.map(fn(item) { int.to_string(item.id) }),
        )
      use client_page <- result.try(
        descriptor(encoded, workspace)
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
    Post, ["items"] -> {
      use value <- result.try(
        api.body(
          req,
          [
            "title",
            "notes",
            "parent_id",
            "session_id",
            "run_id",
            "notify_session_id",
          ],
          {
            use title <- decode.field("title", decode.string)
            use notes <- decode.optional_field("notes", "", decode.string)
            use parent <- decode.optional_field(
              "parent_id",
              None,
              decode.optional(decode.string),
            )
            use session <- decode.optional_field(
              "session_id",
              None,
              decode.optional(decode.string),
            )
            use run <- decode.optional_field(
              "run_id",
              None,
              decode.optional(decode.string),
            )
            use notify <- decode.optional_field(
              "notify_session_id",
              None,
              decode.optional(decode.string),
            )
            decode.success(#(title, notes, parent, session, run, notify))
          },
        ),
      )
      use _ <- result.try(identities([value.3, value.4, value.5]))
      use parent <- result.try(case value.2 {
        None -> Ok(None)
        Some(id) -> identifier(id) |> result.map(Some)
      })
      use item <- result.try(
        work.create_assigned(
          daemon.storage,
          daemon.origins,
          workspace,
          value.0,
          value.1,
          parent,
          value.3,
          value.4,
        )
        |> result.map_error(failure),
      )
      let target = option_target(value.5, value.3)
      Ok(
        api.reply(
          201,
          change(daemon, item, workspace, notify(daemon, target, item, "added")),
        )
        |> response.set_header("location", url(item.id, workspace)),
      )
    }
    Get, ["items", id] -> {
      use id <- result.try(identifier(id))
      use item <- result.try(
        work.get(daemon.storage, daemon.origins, workspace, id)
        |> result.map_error(failure),
      )
      Ok(api.reply(200, value(item)) |> response.set_header("etag", etag(item)))
    }
    Patch, ["items", id] -> {
      use id <- result.try(identifier(id))
      use current <- result.try(
        work.get(daemon.storage, daemon.origins, workspace, id)
        |> result.map_error(failure),
      )
      use _ <- result.try(api.require_match(req, etag(current)))
      use fields <- result.try(
        api.body(
          req,
          [
            "title",
            "notes",
            "session_id",
            "run_id",
            "status",
            "notify_session_id",
          ],
          {
            use title <- decode.optional_field(
              "title",
              current.title,
              decode.string,
            )
            use notes <- decode.optional_field(
              "notes",
              current.notes,
              decode.string,
            )
            use session <- decode.optional_field(
              "session_id",
              current.session,
              decode.optional(decode.string),
            )
            use run <- decode.optional_field(
              "run_id",
              current.run,
              decode.optional(decode.string),
            )
            use status <- decode.optional_field(
              "status",
              work.status_name(current.status),
              decode.string,
            )
            use notify <- decode.optional_field(
              "notify_session_id",
              None,
              decode.optional(decode.string),
            )
            decode.success(#(title, notes, session, run, status, notify))
          },
        ),
      )
      use _ <- result.try(identities([fields.2, fields.3, fields.5]))
      use status <- result.try(
        work.parse_status(fields.4) |> result.map_error(failure),
      )
      use changed <- result.try(
        work.update(
          daemon.storage,
          daemon.origins,
          workspace,
          work.Item(
            ..current,
            title: fields.0,
            notes: fields.1,
            session: fields.2,
            run: fields.3,
            status: status,
          ),
        )
        |> result.map_error(failure),
      )
      Ok(api.reply(
        200,
        change(
          daemon,
          changed,
          workspace,
          notify(
            daemon,
            option_target(fields.5, changed.session),
            changed,
            "changed",
          ),
        ),
      ))
    }
    Delete, ["items", id] -> {
      use id <- result.try(identifier(id))
      use current <- result.try(
        work.get(daemon.storage, daemon.origins, workspace, id)
        |> result.map_error(failure),
      )
      use _ <- result.try(api.require_match(req, etag(current)))
      let requested =
        list.key_find(query, "notify_session_id") |> option.from_result
      use _ <- result.try(identities([requested]))
      use deleted <- result.try(
        work.delete(
          daemon.storage,
          daemon.origins,
          workspace,
          id,
          current.revision,
        )
        |> result.map_error(failure),
      )
      daemon.invalidate(
        [
          url(id, workspace),
          "/extensions/work/items?workspace=" <> uri.percent_encode(workspace),
        ],
        [],
        True,
      )
      Ok(api.reply(
        200,
        json.object([
          #("id", json.string(int.to_string(id))),
          #(
            "notification",
            api.notification(notify(
              daemon,
              option_target(requested, deleted.session),
              deleted,
              "removed",
            )),
          ),
        ]),
      ))
    }
    _, ["items"] | _, ["items", _] ->
      Error(api.Failure(405, "method_not_allowed", "unsupported work method"))
    _, _ -> Error(api.Failure(404, "not_found", "work resource not found"))
  }
}

fn option_target(
  explicit: Option(String),
  fallback: Option(String),
) -> Option(String) {
  case explicit {
    Some(_) -> explicit
    None -> fallback
  }
}

fn after(
  query: List(#(String, String)),
  workspace: String,
  secret: String,
) -> Result(Int, api.Failure) {
  case list.key_find(query, "next") {
    Error(_) -> Ok(0)
    Ok(token) ->
      api.page_state(secret, "work:" <> workspace, token)
      |> result.replace_error(api.invalid("invalid page token"))
      |> result.try(identifier)
  }
}

fn identifier(id: String) -> Result(Int, api.Failure) {
  case int.parse(id) {
    Ok(id) if id > 0 -> Ok(id)
    _ -> Error(api.invalid("invalid work id"))
  }
}

fn url(id: Int, workspace: String) -> String {
  "/extensions/work/items/"
  <> int.to_string(id)
  <> "?workspace="
  <> uri.percent_encode(workspace)
}

fn etag(item: work.Item) -> String {
  api.revision_etag("work", item.id, item.revision)
}

fn value(item: work.Item) -> json.Json {
  json.object([
    #("id", json.string(int.to_string(item.id))),
    #("workspace", json.string(item.workspace)),
    #("title", json.string(item.title)),
    #("notes", json.string(item.notes)),
    #(
      "parent_id",
      json.nullable(item.parent, fn(id) { json.string(int.to_string(id)) }),
    ),
    #("session_id", json.nullable(item.session, json.string)),
    #("run_id", json.nullable(item.run, json.string)),
    #("status", json.string(work.status_name(item.status))),
    #("revision", json.string(int.to_string(item.revision))),
    #("created_at", json.string(item.created_at)),
    #("updated_at", json.string(item.updated_at)),
  ])
}

fn resource(item: work.Item, workspace: String) -> json.Json {
  api.resource(url(item.id, workspace), etag(item), value(item))
}

fn change(
  daemon: extension.Daemon,
  item: work.Item,
  workspace: String,
  notification: api.Notification,
) -> json.Json {
  daemon.invalidate(
    [
      url(item.id, workspace),
      "/extensions/work/items?workspace=" <> uri.percent_encode(workspace),
    ],
    [],
    True,
  )
  json.object([
    #("resource", resource(item, workspace)),
    #("notification", api.notification(notification)),
  ])
}

fn notify(
  daemon: extension.Daemon,
  target: Option(String),
  item: work.Item,
  verb: String,
) -> api.Notification {
  case target {
    None -> api.NotRequested
    Some(session) ->
      case
        notifications.queue(daemon.storage, daemon.inbox, session, item, verb)
      {
        Ok(_) -> api.Queued
        Error(_) -> api.Failed("the session could not accept the work note")
      }
  }
}

fn descriptor(
  encoded: List(#(work.Item, json.Json)),
  workspace: String,
) -> Result(json.Json, String) {
  let items = list.map(encoded, fn(item) { item.0 })
  use declared_actions <- result.try(client_api.actions(actions(workspace)))
  Ok(
    client_api.page(client_api.Page(
      title: "work",
      summary: int.to_string(list.length(items)) <> " items",
      empty_state: "nothing tracked yet",
      glance: Some(glance(items, workspace)),
      actions: declared_actions,
      rows: list.map(encoded, fn(entry) {
        let item = entry.0
        client_api.PageRow(
          id: int.to_string(item.id),
          text: item.title,
          badge: Some(work.status_name(item.status)),
          tone: "plain",
          detail: Some(api.content_preview(item.notes, 4000)),
          resource: entry.1,
        )
      }),
    )),
  )
}

fn actions(workspace: String) -> List(client_api.Action) {
  let query = [#("workspace", client_api.Literal(json.string(workspace)))]
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: [
        client_api.text_field("title", True),
        client_api.text_field("notes", False),
        client_api.text_field("parent_id", False),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "createWork",
          Post,
          "/extensions/work/items",
          201,
        ),
        query: query,
        body: [
          #("/session_id", client_api.Session("/id")),
          ..client_api.form_body(["title", "notes", "parent_id"])
        ],
      ),
    ),
    client_api.Action(
      id: "edit",
      label: "edit",
      keyboard_hint: "ctrl+e",
      confirmation: None,
      fields: [
        client_api.Field(
          ..client_api.text_field("title", False),
          default_binding: Some(client_api.Row("/resource/value/" <> "title")),
        ),
        client_api.Field(
          ..client_api.text_field("notes", False),
          default_binding: Some(client_api.Row("/resource/value/" <> "notes")),
        ),
        client_api.Field(
          ..client_api.choice_field("status", False, [
            "open",
            "active",
            "blocked",
            "done",
            "cancelled",
          ]),
          default_binding: Some(client_api.Row("/resource/value/" <> "status")),
        ),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchWork",
          Patch,
          "/extensions/work/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        query: query,
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [
          #("/notify_session_id", client_api.Session("/id")),
          ..client_api.form_body(["title", "notes", "status"])
        ],
      ),
    ),
    client_api.Action(
      id: "done",
      label: "done",
      keyboard_hint: "ctrl+g",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchWork",
          Patch,
          "/extensions/work/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        query: query,
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [
          #("/status", client_api.Literal(json.string("done"))),
          #("/notify_session_id", client_api.Session("/id")),
        ],
      ),
    ),
    client_api.Action(
      id: "delete",
      label: "remove",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Delete this item?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "deleteWork",
          Delete,
          "/extensions/work/items/{item_id}",
          200,
        ),
        path: [#("item_id", client_api.Row("/resource/value/id"))],
        query: [#("notify_session_id", client_api.Session("/id")), ..query],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
      ),
    ),
  ]
}

fn glance(items: List(work.Item), workspace: String) -> json.Json {
  let rows =
    items
    |> list.filter(fn(item) {
      item.status != work.Done && item.status != work.Cancelled
    })
    |> list.take(12)
    |> list.map(fn(item) {
      json.object([
        #("id", json.string(int.to_string(item.id))),
        #("text", json.string(api.content_preview(item.title, 64))),
        #("badge", json.string(work.status_name(item.status))),
        #("tone", json.string("plain")),
        #("detail", json.null()),
        #("resource", json.null()),
      ])
    })
  json.object([
    #("extension", json.string("work")),
    #("title", json.string("pending work")),
    #("rows", json.array(rows, fn(row) { row })),
    #(
      "url",
      json.string(
        "/extensions/work/items?workspace=" <> uri.percent_encode(workspace),
      ),
    ),
  ])
}

fn identities(ids: List(Option(String))) -> Result(Nil, api.Failure) {
  case
    list.all(ids, fn(id) {
      case id {
        None -> True
        Some(id) -> id != "" && list.length(string.to_utf_codepoints(id)) <= 512
      }
    })
  {
    True -> Ok(Nil)
    False -> Error(api.invalid("invalid session or run identity"))
  }
}

/// Native composition uses this typed bounded read without executing a command.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use items <- result.try(
    work.active(sidebar.storage, sidebar.origins, sidebar.workspace)
    |> result.map_error(fn(error) { failure(error).detail }),
  )
  Ok(page.Glance(
    "active work",
    list.map(items, fn(item) {
      page.Row(
        int.to_string(item.id),
        api.content_preview(item.title, 64),
        work.status_name(item.status),
        page.Active,
        "",
      )
    }),
  ))
}

/// Canonical resource addressed by this extension sidebar.
pub fn resource_url(_session: String, workspace: String) -> String {
  "/extensions/work/items?workspace=" <> uri.percent_encode(workspace)
}
