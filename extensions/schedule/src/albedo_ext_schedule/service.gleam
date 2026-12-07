import albedo_clock
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_ext_schedule/ledger
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Patch, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/uri
import mist

fn failure(error: ledger.Error) -> api.Failure {
  let message = ledger.error_text(error)
  case error {
    ledger.NotFound | ledger.SessionNotFound ->
      api.Failure(404, "not_found", message)
    ledger.Changed -> api.Failure(412, "precondition_failed", message)
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

const max_int64 = 9_223_372_036_854_775_807

fn identifier(text: String) -> Result(Int, api.Failure) {
  case int.parse(text) {
    Ok(id) if id > 0 && id <= max_int64 -> Ok(id)
    _ -> Error(api.invalid("invalid schedule id"))
  }
}

fn param_id(params: List(String)) -> Result(Int, api.Failure) {
  case params {
    [id] -> identifier(id)
    _ -> Error(api.invalid("invalid schedule id"))
  }
}

pub fn routes(_daemon: extension.Daemon) -> List(api.Route(extension.Daemon)) {
  [
    api.Route(
      method: Get,
      path: [api.Lit("jobs")],
      representation: api.JsonRepresentation,
      query: api.Query(["session_id", "limit", "next"]),
      body: api.EmptyBody,
      handle: list_jobs,
    ),
    api.Route(
      method: Post,
      path: [api.Lit("jobs")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: create_job,
    ),
    api.Route(
      method: Get,
      path: [api.Lit("jobs"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: get_job,
    ),
    api.Route(
      method: Patch,
      path: [api.Lit("jobs"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: patch_job,
    ),
    api.Route(
      method: Delete,
      path: [api.Lit("jobs"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: delete_job,
    ),
  ]
}

fn list_jobs(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let query = matched.query
  use session <- result.try(
    list.key_find(query, "session_id")
    |> result.replace_error(api.invalid("session_id is required")),
  )
  use limit <- result.try(api.limit_parameter(query, 50, 200))
  let binding = "schedule:" <> session
  use cursor <- result.try(api.page_cursor(daemon.home, query, binding))
  use after <- result.try(case cursor {
    None -> Ok(0)
    Some(token) -> identifier(token)
  })
  use items <- result.try(
    ledger.page(daemon.storage, session, after, limit)
    |> result.map_error(fn(message) { failure(ledger.Storage(message)) }),
  )
  let supplied = list.length(items)
  let encoded = api.bounded_items(items, 350_000, 0, resource)
  let items = list.map(encoded, fn(item) { item.0 })
  let next =
    api.next_page(
      daemon.home,
      binding,
      supplied == limit || list.length(items) < supplied,
      list.last(items) |> result.map(fn(item) { int.to_string(item.id) }),
    )
  use client_page <- result.try(
    descriptor(encoded, session)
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

fn create_job(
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
      ["session_id", "kind", "prompt", "delay_seconds", "every_seconds"],
      {
        use session <- decode.field("session_id", decode.string)
        use kind <- decode.field("kind", decode.string)
        use prompt <- decode.field("prompt", decode.string)
        use delay <- decode.optional_field(
          "delay_seconds",
          None,
          decode.optional(decode.int),
        )
        use every <- decode.optional_field(
          "every_seconds",
          None,
          decode.optional(decode.int),
        )
        decode.success(#(session, kind, prompt, option.unwrap(delay, 0), every))
      },
    ),
  )
  use _ <- result.try(
    ledger.validate(fields.1, fields.2, Some(fields.3), fields.4)
    |> result.replace_error(api.invalid("invalid schedule candidate")),
  )
  use item <- result.try(
    ledger.save(
      daemon.storage,
      fields.0,
      None,
      fields.1,
      fields.2,
      fields.3,
      fields.4,
    )
    |> result.map_error(failure),
  )
  Ok(api.created(url(item.id), change(daemon, item)))
}

fn get_job(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use item <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  Ok(api.reply_with_etag(200, etag(item), value(item)))
}

fn patch_job(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use current <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, etag(current)))
  use raw <- result.try(option.to_result(
    matched.body,
    api.invalid("request body is required"),
  ))
  use fields <- result.try(
    api.body_from(raw, ["kind", "prompt", "delay_seconds", "every_seconds"], {
      use kind <- decode.optional_field("kind", current.kind, decode.string)
      use prompt <- decode.optional_field(
        "prompt",
        current.prompt,
        decode.string,
      )
      use delay <- decode.optional_field(
        "delay_seconds",
        None,
        decode.optional(decode.int),
      )
      use every <- decode.optional_field(
        "every_seconds",
        current.every,
        decode.optional(decode.int),
      )
      decode.success(#(kind, prompt, delay, every))
    }),
  )
  use _ <- result.try(
    ledger.validate(fields.0, fields.1, fields.2, fields.3)
    |> result.replace_error(api.invalid("invalid schedule candidate")),
  )
  let next_at = case fields.2 {
    None -> current.next_at
    Some(delay) -> albedo_clock.system_seconds() + delay
  }
  use changed <- result.try(
    ledger.update_observed(
      daemon.storage,
      ledger_sql.JobRow(
        ..current,
        kind: fields.0,
        prompt: fields.1,
        next_at: next_at,
        every: fields.3,
      ),
    )
    |> result.map_error(failure),
  )
  Ok(api.reply(200, change(daemon, changed)))
}

fn delete_job(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(param_id(matched.params))
  use current <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, etag(current)))
  use _ <- result.try(
    ledger.delete_observed(daemon.storage, id, current.revision)
    |> result.map_error(failure),
  )
  daemon.invalidate(
    [url(id), resource_url(current.session, "")],
    [current.session],
    False,
  )
  Ok(api.reply(
    200,
    json.object([
      #("id", json.string(int.to_string(id))),
      #("notification", api.notification(api.NotRequested)),
    ]),
  ))
}

fn url(id: Int) -> String {
  "/extensions/schedule/jobs/" <> int.to_string(id)
}

fn etag(item: ledger.Job) -> String {
  api.revision_etag("schedule", item.id, item.revision)
}

fn value(item: ledger.Job) -> json.Json {
  json.object([
    #("id", json.string(int.to_string(item.id))),
    #("session_id", json.string(item.session)),
    #("kind", json.string(item.kind)),
    #("prompt", json.string(item.prompt)),
    #("next_at", json.string(albedo_clock.format_rfc3339(item.next_at * 1000))),
    #("every_seconds", json.nullable(item.every, json.int)),
    #("revision", json.string(int.to_string(item.revision))),
    #("created_at", json.nullable(item.created_at, json.string)),
    #("updated_at", json.nullable(item.updated_at, json.string)),
  ])
}

fn resource(item: ledger.Job) -> json.Json {
  api.resource(url(item.id), etag(item), value(item))
}

fn change(daemon: extension.Daemon, item: ledger.Job) -> json.Json {
  daemon.invalidate(
    [url(item.id), resource_url(item.session, "")],
    [item.session],
    False,
  )
  json.object([
    #("resource", resource(item)),
    #("notification", api.notification(api.NotRequested)),
  ])
}

/// The session's next 12 jobs for the chat sidebar, soonest first, each led
/// by its timing: `in 4m`, `every 1h`, or `heartbeat 10m`.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use jobs <- result.try(ledger.list(sidebar.storage, sidebar.session, 12))
  let now = albedo_clock.system_seconds()
  Ok(page.Glance(
    "scheduled",
    list.map(jobs, fn(job) {
      let timing = case job.kind, job.every {
        "heartbeat", Some(every) -> "heartbeat " <> span(every)
        _, Some(every) -> "every " <> span(every)
        _, None -> "in " <> span(int.max(job.next_at - now, 0))
      }
      page.Row(
        int.to_string(job.id),
        timing <> " · " <> api.content_preview(job.prompt, 64),
        job.kind,
        page.Plain,
        "",
      )
    }),
  ))
}

/// Canonical resource addressed by this extension sidebar.
pub fn resource_url(session: String, _workspace: String) -> String {
  "/extensions/schedule/jobs?session_id=" <> uri.percent_encode(session)
}

/// Whole seconds in their largest whole unit, rounded down: 90 is `1m`.
fn span(seconds: Int) -> String {
  case seconds {
    _ if seconds >= 86_400 -> int.to_string(seconds / 86_400) <> "d"
    _ if seconds >= 3600 -> int.to_string(seconds / 3600) <> "h"
    _ if seconds >= 60 -> int.to_string(seconds / 60) <> "m"
    _ -> int.to_string(seconds) <> "s"
  }
}

fn descriptor(
  items: List(#(ledger.Job, json.Json)),
  session: String,
) -> Result(json.Json, String) {
  use declared_actions <- result.try(client_api.actions(actions(session)))
  Ok(
    client_api.page(client_api.Page(
      title: "schedule",
      summary: int.to_string(list.length(items)) <> " jobs",
      empty_state: "no scheduled prompts",
      glance: None,
      actions: declared_actions,
      rows: list.map(items, fn(entry) {
        let item = entry.0
        client_api.PageRow(
          id: int.to_string(item.id),
          text: api.content_preview(item.prompt, 1000),
          badge: Some(item.kind),
          tone: "plain",
          detail: None,
          resource: entry.1,
        )
      }),
    )),
  )
}

fn actions(session: String) -> List(client_api.Action) {
  let fields = [
    client_api.choice_field("kind", True, ["once", "recurring", "heartbeat"]),
    client_api.text_field("prompt", True),
    client_api.integer_field("delay_seconds", False),
    client_api.integer_field("every_seconds", False),
  ]
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: fields,
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "createSchedule",
          Post,
          "/extensions/schedule/jobs",
          201,
        ),
        body: [
          #("/session_id", client_api.Literal(json.string(session))),
          ..client_api.form_body([
            "kind",
            "prompt",
            "delay_seconds",
            "every_seconds",
          ])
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
          ..client_api.choice_field("kind", False, [
            "once",
            "recurring",
            "heartbeat",
          ]),
          default_binding: Some(client_api.Row("/resource/value/" <> "kind")),
        ),
        client_api.Field(
          ..client_api.text_field("prompt", False),
          default_binding: Some(client_api.Row("/resource/value/" <> "prompt")),
        ),
        client_api.integer_field("delay_seconds", False),
        client_api.Field(
          ..client_api.integer_field("every_seconds", False),
          default_binding: Some(client_api.Row(
            "/resource/value/" <> "every_seconds",
          )),
        ),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchSchedule",
          Patch,
          "/extensions/schedule/jobs/{job_id}",
          200,
        ),
        path: [#("job_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: client_api.form_body([
          "kind",
          "prompt",
          "delay_seconds",
          "every_seconds",
        ]),
      ),
    ),
    client_api.Action(
      id: "once",
      label: "run once",
      keyboard_hint: "",
      confirmation: None,
      fields: [
        client_api.integer_field("delay_seconds", False),
      ],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "patchSchedule",
          Patch,
          "/extensions/schedule/jobs/{job_id}",
          200,
        ),
        path: [#("job_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
        body: [
          #("/kind", client_api.Literal(json.string("once"))),
          #("/every_seconds", client_api.Literal(json.null())),
          ..client_api.form_body(["delay_seconds"])
        ],
      ),
    ),
    client_api.Action(
      id: "delete",
      label: "delete",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Delete this scheduled prompt?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "deleteSchedule",
          Delete,
          "/extensions/schedule/jobs/{job_id}",
          200,
        ),
        path: [#("job_id", client_api.Row("/resource/value/id"))],
        headers: [#("If-Match", client_api.Row("/resource/etag"))],
      ),
    ),
  ]
}
