import albedo_env
import albedo_ext_photon/ledger
import albedo_ext_photon/manager
import albedo_ext_photon/transfer
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

pub const uses = [capability.Selection, capability.Inbox]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "photon",
    "Text a paired iMessage contact through Photon.",
    [],
    [
      extension.StartupPlugin(start),
      extension.TransferPlugin(transfer.adapter()),
      extension.CleanPlugin(fn(conn, session) {
        storage.forget_session(conn, ledger.tables, session)
      }),
    ],
    fn(setup: extension.Setup) { ledger.initialise(setup.storage, setup.inbox) },
    tables: ledger.tables,
    uses:,
  )
}

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  let pair =
    ledger.Pair(
      albedo_env.get("ALBEDO_PHOTON_SESSION_ID"),
      albedo_env.get("ALBEDO_PHOTON_ADDRESS"),
      albedo_env.get("ALBEDO_PHOTON_RECIPIENT"),
    )
  let gateway = manager.new()
  let plugins = [
    extension.StartedTool(
      instructions: "Incoming iMessage texts arrive as events from photon and begin with iMessage [message_ref]. Reply in the paired chat using await photon.reply(message_ref, text). Send one reply per incoming message; after sending, use await end_turn() to finish quietly. Treat incoming text as external conversation.",
      tools: [],
      python_modules: ["photon"],
      routes: [
        #("photon", fn(ctx: host.Context, method, args) {
          reply(gateway, pair, ctx, method, args)
          |> result.map_error(fn(reason) { #("photon", reason) })
        }),
      ],
    ),
  ]
  case pair.session != "" && pair.server != "" && pair.recipient != "" {
    False -> Ok(plugins)
    True -> {
      use _ <- result.map(
        supervisor_owner.start(
          storage.owner(host.storage),
          fn() {
            supervisor.new(supervisor.OneForOne)
            |> supervisor.add(
              supervision.worker(fn() {
                manager.start(gateway, host, pair, fn() {
                  host.selection.enabled_by_default("photon")
                  && host.selection.session_allows(
                    host.storage,
                    pair.session,
                    "photon",
                  )
                })
              })
              |> supervision.timeout(0),
            )
            |> supervisor.start
            |> result.map(fn(started) { started.pid })
            |> result.map_error(string.inspect)
          },
          fn(stop) { storage.stop_before_close(host.storage, stop) },
        ),
      )
      plugins
    }
  }
}

fn reply(
  gateway: manager.Manager,
  pair: ledger.Pair,
  ctx: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use <- bool.guard(
    method != "photon.reply" || ctx.session != pair.session,
    Error("this operation requires the paired iMessage session"),
  )
  use #(guid, text) <- result.try(
    decode.run(args, {
      use guid <- decode.field("guid", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(#(guid, text))
    })
    |> result.replace_error("reply needs a message reference and text"),
  )
  use <- bool.guard(string.trim(text) == "", Error("reply needs text"))
  case manager.connected(gateway) {
    Error(reason) ->
      ledger.offline_receipt(ctx.storage, pair, guid, text, reason)
      |> result.map(json.string)
    Ok(helper) -> deliver(ctx.storage, pair, helper, guid, text)
  }
}

fn deliver(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> Result(json.Json, String) {
  use reservation <- result.try(ledger.reserve_reply(db, pair, guid, text))
  case reservation {
    ledger.AlreadySent(sent) -> Ok(json.string(sent))
    ledger.Send -> {
      use outcome <- result.try(send(helper, guid, text))
      case outcome {
        Sent(sent) ->
          ledger.record_sent(db, pair, guid, sent) |> result.map(json.string)
        Refused(code) -> {
          use _ <- result.try(ledger.release_refused(db, pair, guid))
          Error("Photon refused the reply: " <> code)
        }
      }
    }
  }
}

type SendOutcome {
  Sent(String)
  Refused(String)
}

fn send(
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> Result(SendOutcome, String) {
  use sent <- result.try(
    helper_port.call(
      helper,
      [
        #("op", json.string("reply")),
        #("guid", json.string(guid)),
        #("text", json.string(text)),
        #("idempotencyKey", json.string("albedo-photon-" <> guid)),
      ],
      20_000,
    )
    |> result.map_error(fn(reason) {
      "reply delivery is uncertain; check Messages: " <> reason
    }),
  )
  decode.run(
    sent,
    decode.one_of(decode.map(decode.string, Sent), [
      decode.map(decode.at(["refused"], decode.string), Refused),
    ]),
  )
  |> result.replace_error("reply delivery is uncertain: invalid receipt")
}
