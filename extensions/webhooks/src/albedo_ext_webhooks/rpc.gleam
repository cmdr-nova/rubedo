import albedo_ext_webhooks/ledger as hooks
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/storage
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}
import gleam/result

pub fn handle(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  rpc.serve(
    method,
    args,
    fn(method, args) { dispatch(context, method, args) },
    describe,
  )
}

fn describe(error: hooks.Error) -> #(String, String) {
  case error {
    hooks.Invalid(message) -> #("invalid", message)
    hooks.Denied -> #("denied", "agent webhook management is disabled")
    hooks.NotFound -> #("not_found", "hook or delivery not found")
    hooks.Conflict -> #("conflict", "hook changed; list and retry")
    hooks.Unauthorized -> #("unauthorized", "invalid signature")
    hooks.Overloaded -> #("overloaded", "inbox full")
    hooks.Gone(..) -> #("moved", "this session moved to another daemon")
    hooks.Storage(message) -> #("storage", message)
  }
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, hooks.Error) {
  rpc.args(args, allowed, decoder, hooks.Invalid("invalid webhook arguments"))
}

fn id_revision_decoder() -> decode.Decoder(#(String, Int)) {
  use id <- decode.field("id", decode.string)
  use revision <- decode.field("revision", decode.int)
  decode.success(#(id, revision))
}

fn changed(context: host.Context, hook: hooks.Hook) -> Nil {
  context.invalidate(
    [
      "/extensions/webhooks/hooks",
      "/extensions/webhooks/hooks/" <> hook.id <> "?view=configuration",
    ],
    [hook.session],
    False,
  )
}

fn dispatch(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, hooks.Error) {
  let db = context.storage
  let session = context.session
  let actor = hooks.Agent(session)
  let view = fn(hook) { hooks.to_json(hook, context.intake_port()) }
  case method {
    "webhooks.list" -> {
      use _ <- result.try(parse(args, [], decode.success(Nil)))
      hooks.list(db, actor, session) |> result.map(json.array(_, view))
    }
    "webhooks.delivery" -> delivery(db, session, args)
    "webhooks.create" -> {
      let decoder = {
        use name <- decode.field("name", decode.string)
        use secret <- decode.optional_field(
          "secret",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(name, secret))
      }
      use #(name, secret) <- result.try(parse(args, ["name", "secret"], decoder))
      use receipt <- result.map(hooks.create(db, actor, session, name, secret))
      changed(context, receipt.hook)
      provisioned(receipt, view)
    }
    "webhooks.rotate" -> {
      let decoder = {
        use #(id, revision) <- decode.then(id_revision_decoder())
        use secret <- decode.optional_field(
          "secret",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(id, revision, secret))
      }
      use #(id, revision, secret) <- result.try(parse(
        args,
        ["id", "revision", "secret"],
        decoder,
      ))
      use receipt <- result.map(hooks.rotate(
        db,
        actor,
        session,
        id,
        revision,
        secret,
      ))
      changed(context, receipt.hook)
      provisioned(receipt, view)
    }
    "webhooks.configure" -> configure(context, args)
    "webhooks.enable" | "webhooks.disable" | "webhooks.delete" -> {
      use #(id, revision) <- result.try(parse(
        args,
        ["id", "revision"],
        id_revision_decoder(),
      ))
      use updated <- result.map(case method {
        "webhooks.delete" -> hooks.delete(db, actor, session, id, revision)
        _ ->
          hooks.set_enabled(
            db,
            actor,
            session,
            id,
            revision,
            method == "webhooks.enable",
          )
      })
      changed(context, updated)
      view(updated)
    }
    _ -> Error(hooks.Invalid("unknown webhook method"))
  }
}

fn delivery(
  db: storage.Storage,
  session: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, hooks.Error) {
  use id <- result.try(parse(
    args,
    ["id"],
    decode.field("id", decode.string, decode.success),
  ))
  use item <- result.try(hooks.delivery(db, session, id))
  let body = bit_array.to_string(item.body) |> result.unwrap("[binary payload]")
  Ok(
    json.object([
      #("id", json.string(item.id)),
      #("hook", json.string(item.hook)),
      #("name", json.string(item.name)),
      #("body", json.string(body)),
    ]),
  )
}

fn configure(
  context: host.Context,
  args: dynamic.Dynamic,
) -> Result(json.Json, hooks.Error) {
  let db = context.storage
  let session = context.session
  let actor = hooks.Agent(session)
  let decoder = {
    use #(id, revision) <- decode.then(id_revision_decoder())
    use header <- decode.field("header", decode.string)
    use prefix <- decode.field("prefix", decode.string)
    decode.success(#(id, revision, header, prefix))
  }
  use #(id, revision, header, prefix) <- result.try(parse(
    args,
    ["id", "revision", "header", "prefix"],
    decoder,
  ))
  use updated <- result.map(hooks.configure(
    db,
    actor,
    session,
    id,
    revision,
    header,
    prefix,
  ))
  changed(context, updated)
  hooks.to_json(updated, context.intake_port())
}

fn provisioned(
  receipt: hooks.Provisioned,
  view: fn(hooks.Hook) -> json.Json,
) -> json.Json {
  json.object([
    #("hook", view(receipt.hook)),
    #("secret", json.string(receipt.secret)),
  ])
}
