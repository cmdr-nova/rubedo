//// Bearer management and raw signed intake share one canonical mount.

import albedo_bytes/digest
import albedo_ext_webhooks/ledger as hooks
import albedo_sdk/extension
import albedo_sdk/http_api.{Lit, Param} as api
import albedo_sdk/storage
import albedo_sdk/webhook_address as webhook_intake
import albedo_web/etag
import gleam/bit_array
import gleam/dynamic/decode
import gleam/http.{type Method, Delete, Get, Patch, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub fn admission(path: List(String), method: Method) -> extension.Admission {
  extension.Admission(
    case method, path {
      Post, ["hooks", _, "deliveries"] -> extension.SignedBody
      _, _ -> extension.DaemonToken
    },
    65_536,
  )
}

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  api.dispatch(routes(daemon), daemon, path, req)
}

fn routes(daemon: extension.Daemon) -> List(api.Route(extension.Daemon)) {
  let _daemon = daemon
  [
    api.Route(
      Get,
      [Lit("hooks")],
      api.JsonRepresentation,
      api.Query(["session_id", "limit", "next"]),
      api.EmptyBody,
      handle_list_hooks,
    ),
    api.Route(
      Post,
      [Lit("hooks")],
      api.JsonRepresentation,
      api.Query([]),
      api.JsonBody,
      handle_create_hook,
    ),
    api.Route(
      Get,
      [Lit("hooks"), Param],
      api.JsonRepresentation,
      api.Query(["view"]),
      api.EmptyBody,
      handle_get_hook,
    ),
    api.Route(
      Patch,
      [Lit("hooks"), Param],
      api.JsonRepresentation,
      api.Query(["view"]),
      api.JsonBody,
      handle_patch_hook,
    ),
    api.Route(
      Delete,
      [Lit("hooks"), Param],
      api.JsonRepresentation,
      api.Query(["view"]),
      api.EmptyBody,
      handle_delete_hook,
    ),
    api.Route(
      Post,
      [Lit("hooks"), Param, Lit("secret")],
      api.JsonRepresentation,
      api.Query([]),
      api.JsonBody,
      handle_rotate_secret,
    ),
    api.Route(
      Post,
      [Lit("hooks"), Param, Lit("deliveries")],
      api.JsonRepresentation,
      api.Query([]),
      api.RawBody,
      handle_deliver,
    ),
    api.Route(
      Get,
      [Lit("hooks"), Param, Lit("deliveries")],
      api.JsonRepresentation,
      api.Query(["state", "limit", "next"]),
      api.EmptyBody,
      handle_list_deliveries,
    ),
    api.Route(
      Get,
      [Lit("deliveries"), Param],
      api.JsonRepresentation,
      api.Query([]),
      api.EmptyBody,
      handle_get_delivery,
    ),
    api.Route(
      Get,
      [Lit("permissions"), Param],
      api.JsonRepresentation,
      api.Query([]),
      api.EmptyBody,
      handle_get_permission,
    ),
    api.Route(
      Patch,
      [Lit("permissions"), Param],
      api.JsonRepresentation,
      api.Query([]),
      api.JsonBody,
      handle_patch_permission,
    ),
  ]
}

fn failure(error: hooks.Error) -> api.Failure {
  case error {
    hooks.Invalid("name already used" as detail) ->
      api.Failure(409, "name_conflict", detail)
    hooks.Invalid("session webhook limit reached" as detail) ->
      api.Failure(409, "hook_limit", detail)
    hooks.Invalid("webhook body exceeds 64 KiB" as detail) ->
      api.Failure(413, "body_too_large", detail)
    hooks.Invalid(detail) -> api.invalid(detail)
    hooks.NotFound ->
      api.Failure(404, "not_found", "hook, session, or delivery not found")
    hooks.Denied ->
      api.Failure(
        403,
        "permission_denied",
        "agent webhook management is disabled",
      )
    hooks.Conflict ->
      api.Failure(412, "precondition_failed", "webhook configuration changed")
    hooks.Unauthorized ->
      api.Failure(
        403,
        "invalid_signature",
        "missing or invalid webhook signature",
      )
    hooks.Overloaded -> api.Failure(429, "inbox_full", "webhook inbox is full")
    hooks.Gone(..) ->
      api.Failure(410, "session_moved", "this session moved to another daemon")
    hooks.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn single_param(matched: api.Matched) -> Result(String, api.Failure) {
  case matched.params {
    [id] -> Ok(id)
    _ -> Error(api.Failure(404, "not_found", "webhook route not found"))
  }
}

fn handle_list_hooks(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use limit <- result.try(api.limit_parameter(matched.query, 50, 200))
  let session = list.key_find(matched.query, "session_id") |> option.from_result
  use _ <- result.try(case session {
    Some(value) ->
      case string.trim(value) != "", api.scalar_prefix(value, 256) == value {
        True, True -> Ok(Nil)
        _, _ ->
          Error(api.invalid("session_id must contain 1 to 256 characters"))
      }
    None -> Ok(Nil)
  })
  use after <- result.try(page_after(
    daemon.home,
    matched.query,
    "hooks:" <> option.unwrap(session, ""),
  ))
  use found <- result.try(
    hooks.list_page(daemon.storage, session, after, limit + 1)
    |> result.map_error(failure),
  )
  let encoded =
    api.bounded_items(
      list.take(found, limit),
      api.response_limit - 1025,
      1,
      hook_view(_, daemon.intake_port()),
    )
  let items = list.map(encoded, fn(item) { item.0 })
  let next =
    api.next_page(
      daemon.home,
      "hooks:" <> option.unwrap(session, ""),
      list.length(items) < list.length(found),
      list.last(items) |> result.map(fn(item) { item.hook.id }),
    )
  Ok(api.reply(
    200,
    json.object([
      #("items", json.array(encoded, fn(item) { item.1 })),
      #("next", next),
    ]),
  ))
}

fn handle_create_hook(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use fields <- result.try(
    api.matched_body(
      matched,
      [
        "session_id",
        "name",
        "enabled",
        "signature_header",
        "signature_prefix",
        "secret",
      ],
      {
        use session <- decode.field("session_id", api.bounded_string(256, True))
        use name <- decode.field("name", decode.string)
        use enabled <- decode.optional_field("enabled", True, decode.bool)
        use header <- decode.optional_field(
          "signature_header",
          "x-albedo-signature",
          decode.string,
        )
        use prefix <- decode.optional_field(
          "signature_prefix",
          "sha256=",
          decode.string,
        )
        use secret <- decode.optional_field(
          "secret",
          None,
          decode.string |> decode.map(Some),
        )
        decode.success(#(
          session,
          hooks.Definition(name, enabled, header, prefix),
          secret,
        ))
      },
    ),
  )
  use provisioned <- result.try(
    hooks.create_configured_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      fields.0,
      fields.1,
      fields.2,
    )
    |> result.map_error(fn(error) {
      case error {
        hooks.Conflict ->
          api.Failure(
            409,
            "hook_conflict",
            "hook name already exists or session hook limit reached",
          )
        _ -> failure(error)
      }
    }),
  )
  changed(daemon, provisioned.hook)
  Ok(
    api.reply(201, change(provisioned.hook, Some(provisioned.secret)))
    |> response.set_header("location", configuration_url(provisioned.hook.id)),
  )
}

fn handle_get_hook(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  let db = daemon.storage
  use #(hook, overview) <- result.try(
    storage.snapshot(db, fn(connection) {
      use hook <- result.try(
        hooks.find_in(connection, id) |> result.map_error(failure),
      )
      use view <- result.try(configuration_view(matched.query, False))
      use overview <- result.map(case view {
        True -> Ok(None)
        False ->
          hooks.overview_in(db, connection, hook)
          |> result.map_error(failure)
          |> result.map(Some)
      })
      #(hook, overview)
    }),
  )
  let value = case overview {
    None -> configuration(hook)
    Some(overview) -> hook_view(overview, daemon.intake_port())
  }
  Ok(api.reply(200, value) |> response.set_header("etag", hook_etag(hook)))
}

fn handle_patch_hook(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use _ <- result.try(configuration_view(matched.query, True))
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, hook_etag(current)))
  use definition <- result.try(
    api.matched_body(
      matched,
      ["name", "enabled", "signature_header", "signature_prefix"],
      {
        use name <- decode.optional_field("name", current.name, decode.string)
        use enabled <- decode.optional_field(
          "enabled",
          current.enabled,
          decode.bool,
        )
        use header <- decode.optional_field(
          "signature_header",
          current.signature_header,
          decode.string,
        )
        use prefix <- decode.optional_field(
          "signature_prefix",
          current.signature_prefix,
          decode.string,
        )
        decode.success(hooks.Definition(name, enabled, header, prefix))
      },
    ),
  )
  use hook <- result.try(
    hooks.patch(daemon.storage, hooks.Human, current, definition)
    |> result.map_error(failure),
  )
  changed(daemon, hook)
  Ok(api.reply(200, change(hook, None)))
}

fn handle_delete_hook(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use _ <- result.try(configuration_view(matched.query, True))
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, hook_etag(current)))
  use hook <- result.try(
    hooks.delete_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      current.session,
      id,
      current.revision,
    )
    |> result.map_error(failure),
  )
  changed(daemon, hook)
  Ok(api.reply(
    200,
    json.object([
      #("id", json.string(id)),
      #("notification", api.notification(api.NotRequested)),
    ]),
  ))
}

fn handle_rotate_secret(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, hook_etag(current)))
  use secret <- result.try(api.matched_body(
    matched,
    ["secret"],
    decode.optional_field(
      "secret",
      None,
      decode.string |> decode.map(Some),
      decode.success,
    ),
  ))
  use provisioned <- result.try(
    hooks.rotate_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      current.session,
      id,
      current.revision,
      secret,
    )
    |> result.map_error(failure),
  )
  changed(daemon, provisioned.hook)
  Ok(api.reply(200, change(provisioned.hook, Some(provisioned.secret))))
}

fn handle_deliver(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  let event_key =
    request.get_header(req, "x-albedo-event-id") |> option.from_result
  use delivery <- result.try(
    hooks.accept_at(
      daemon.storage,
      daemon.inbox,
      daemon.home,
      id,
      req.headers,
      req.body,
      event_key,
    )
    |> result.map_error(fn(error) {
      case error {
        hooks.Conflict ->
          api.Failure(
            409,
            "event_conflict",
            "event id already used for a different body",
          )
        hooks.Gone(session, name, url, first) -> {
          case first {
            True ->
              daemon.tell_refused(session, "A delivery to webhook " <> name)
            False -> Nil
          }
          api.Failure(
            410,
            "session_moved",
            moved_detail(daemon.moved_host(session), url),
          )
        }
        _ -> failure(error)
      }
    }),
  )
  let sessions = case hooks.find(daemon.storage, id) {
    Ok(hook) -> [hook.session]
    Error(_) -> []
  }
  daemon.invalidate(
    [
      "/extensions/webhooks/hooks",
      "/extensions/webhooks/hooks/" <> id,
      "/extensions/webhooks/hooks/" <> id <> "/deliveries",
    ],
    sessions,
    False,
  )
  Ok(api.reply(202, json.object([#("delivery_id", json.string(delivery))])))
}

fn moved_detail(destination: Option(String), url: Option(String)) -> String {
  let host = option.unwrap(destination, "another daemon")
  case url {
    Some(url) ->
      "this hook's session moved to " <> host <> "; send deliveries to " <> url
    None ->
      "this hook's session moved to "
      <> host
      <> ", which has no url for this hook; ask its owner for one there"
  }
}

fn handle_list_deliveries(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use limit <- result.try(api.limit_parameter(matched.query, 50, 200))
  let state = list.key_find(matched.query, "state") |> result.unwrap("all")
  use _ <- result.try(
    case list.contains(["pending", "delivered", "all"], state) {
      True -> Ok(Nil)
      False -> Error(api.invalid("invalid delivery state"))
    },
  )
  let binding = "deliveries:" <> id <> ":" <> state
  use after <- result.try(page_after(daemon.home, matched.query, binding))
  use found <- result.try(
    hooks.receipts(daemon.storage, id, state, after, limit + 1)
    |> result.map_error(failure),
  )
  let encoded =
    api.bounded_items(
      list.take(found, limit),
      api.response_limit - 1025,
      1,
      receipt,
    )
  let items = list.map(encoded, fn(item) { item.0 })
  let next =
    api.next_page(
      daemon.home,
      binding,
      list.length(items) < list.length(found),
      list.last(items) |> result.map(fn(item) { item.id }),
    )
  Ok(api.reply(
    200,
    json.object([
      #("items", json.array(encoded, fn(item) { item.1 })),
      #("next", next),
    ]),
  ))
}

fn handle_get_delivery(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use #(item, body) <- result.try(
    hooks.receipt(daemon.storage, id) |> result.map_error(failure),
  )
  let #(encoding, data) = case bit_array.to_string(body) {
    Ok(text) -> #("utf8", text)
    Error(_) -> #("base64", digest.base64(body))
  }
  Ok(api.reply(
    200,
    json.object(
      list.append(receipt_fields(item), [
        #(
          "payload",
          json.object([
            #("encoding", json.string(encoding)),
            #("data", json.string(data)),
          ]),
        ),
      ]),
    ),
  ))
}

fn handle_get_permission(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use session <- result.try(single_param(matched))
  use permission <- result.try(
    hooks.permission(daemon.storage, session) |> result.map_error(failure),
  )
  Ok(
    api.reply(200, permission_value(permission))
    |> response.set_header("etag", permission_etag(permission)),
  )
}

fn handle_patch_permission(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use session <- result.try(single_param(matched))
  use current <- result.try(
    hooks.permission(daemon.storage, session) |> result.map_error(failure),
  )
  use _ <- result.try(api.require_match(req, permission_etag(current)))
  use enabled <- result.try(api.matched_body(
    matched,
    ["agent_manage"],
    decode.optional_field(
      "agent_manage",
      current.agent_manage,
      decode.bool,
      decode.success,
    ),
  ))
  use permission <- result.try(
    hooks.patch_permission(daemon.storage, current, enabled)
    |> result.map_error(failure),
  )
  daemon.invalidate(
    ["/extensions/webhooks/permissions/" <> session],
    [session],
    False,
  )
  Ok(api.reply(
    200,
    json.object([
      #(
        "resource",
        api.resource(
          "/extensions/webhooks/permissions/" <> session,
          permission_etag(permission),
          permission_value(permission),
        ),
      ),
      #("notification", api.notification(api.NotRequested)),
    ]),
  ))
}

fn page_after(
  home: String,
  query: List(#(String, String)),
  binding: String,
) -> Result(String, api.Failure) {
  api.page_cursor(home, query, binding)
  |> result.map(option.unwrap(_, ""))
}

fn configuration_view(
  query: List(#(String, String)),
  required: Bool,
) -> Result(Bool, api.Failure) {
  case list.key_find(query, "view"), required {
    Ok("configuration"), _ -> Ok(True)
    Error(_), False -> Ok(False)
    _, _ -> Error(api.invalid("view=configuration is required"))
  }
}

fn configuration_url(id: String) -> String {
  "/extensions/webhooks/hooks/" <> id <> "?view=configuration"
}

fn revision(hook: hooks.Hook) -> String {
  "hook-revision-" <> int.to_string(hook.revision)
}

fn hook_etag(hook: hooks.Hook) -> String {
  etag.strong(json.to_string(configuration(hook)))
}

fn configuration(hook: hooks.Hook) -> json.Json {
  json.object([
    #("id", json.string(hook.id)),
    #("session_id", json.string(hook.session)),
    #("name", json.string(hook.name)),
    #("enabled", json.bool(hook.enabled)),
    #("signature_header", json.string(hook.signature_header)),
    #("signature_prefix", json.string(hook.signature_prefix)),
    #("revision", json.string(revision(hook))),
  ])
}

fn resource(hook: hooks.Hook) -> json.Json {
  api.resource(configuration_url(hook.id), hook_etag(hook), configuration(hook))
}

fn hook_view(overview: hooks.Overview, port: Result(Int, Nil)) -> json.Json {
  json.object([
    #("configuration_resource", resource(overview.hook)),
    #(
      "delivery_url",
      json.nullable(option.from_result(port), fn(port) {
        json.string(webhook_intake.delivery_url(port, overview.hook.id))
      }),
    ),
    #("pending_count", json.int(overview.pending)),
    #(
      "deferral_reason",
      json.nullable(overview.deferral, api.reason("delivery_deferred", _)),
    ),
  ])
}

fn change(hook: hooks.Hook, secret: Option(String)) -> json.Json {
  let fields = [
    #("resource", resource(hook)),
    #("notification", api.notification(api.NotRequested)),
  ]
  json.object(case secret {
    None -> fields
    Some(value) -> [#("secret", json.string(value)), ..fields]
  })
}

fn changed(daemon: extension.Daemon, hook: hooks.Hook) -> Nil {
  daemon.invalidate(
    ["/extensions/webhooks/hooks", configuration_url(hook.id)],
    [hook.session],
    False,
  )
}

fn permission_value(permission: hooks.Permission) -> json.Json {
  json.object([
    #("session_id", json.string(permission.session)),
    #("agent_manage", json.bool(permission.agent_manage)),
    #(
      "revision",
      json.string("hook-permission-" <> int.to_string(permission.revision)),
    ),
  ])
}

fn permission_etag(permission: hooks.Permission) -> String {
  etag.strong(json.to_string(permission_value(permission)))
}

fn receipt_fields(item: hooks.Receipt) -> List(#(String, json.Json)) {
  [
    #("id", json.string(item.id)),
    #("hook_id", json.string(item.hook)),
    #("session_id", json.string(item.session)),
    #("received_at", json.string(item.received_at)),
    #("delivered_at", json.nullable(item.delivered_at, json.string)),
    #("attempts", json.int(item.attempts)),
    #(
      "deferral_reason",
      json.nullable(item.deferral, api.reason("delivery_deferred", _)),
    ),
  ]
}

fn receipt(item: hooks.Receipt) -> json.Json {
  json.object(receipt_fields(item))
}
