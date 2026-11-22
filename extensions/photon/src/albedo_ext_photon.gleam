import albedo_ext_photon/config
import albedo_ext_photon/delivery
import albedo_ext_photon/ledger
import albedo_ext_photon/manager
import albedo_ext_photon/status
import albedo_ext_photon/transfer
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import sqlight

pub const uses = [
  capability.Selection,
  capability.Inbox,
  capability.Correspondence,
]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "photon",
    "Text a paired iMessage contact through Photon.",
    [],
    [
      extension.StartupPlugin(start),
      extension.ExternalAnswerPlugin(record_answer),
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
  let gateway = manager.new()
  use _ <- result.map(
    supervisor_owner.start(
      storage.owner(host.storage),
      fn() {
        supervisor.new(supervisor.OneForOne)
        |> supervisor.add(
          supervision.worker(fn() { manager.start(gateway, host) })
          |> supervision.timeout(0),
        )
        |> supervisor.start
        |> result.map(fn(started) { started.pid })
        |> result.map_error(string.inspect)
      },
      fn(stop) { storage.stop_before_close(host.storage, stop) },
    ),
  )
  [
    extension.StartedTool(
      instructions: "Incoming iMessage texts arrive as events from photon and begin with iMessage [message_ref]. Your normal final text on that turn is sent back as one iMessage. To send explicitly, use await photon.reply(message_ref, text); pass thread=True to show the reply under that message, which helps when answering an earlier text. Treat incoming text as external conversation.",
      tools: [],
      python_modules: ["photon"],
      routes: [
        #("photon", fn(ctx: host.Context, method, args) {
          reply(gateway, ctx, method, args)
          |> result.map_error(fn(reason) { #("photon", reason) })
        }),
      ],
    ),
    status.plugin(gateway),
  ]
}

fn record_answer(
  conn: sqlight.Connection,
  answer: extension.ExternalAnswer,
) -> Result(Nil, String) {
  ledger.enqueue_answer(conn, answer.session, answer.letter_id, answer.text)
}

fn reply(
  gateway: manager.Manager,
  ctx: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use pair <- result.try(
    config.pair() |> option.to_result("iMessage pairing is not configured"),
  )
  use <- bool.guard(
    method != "photon.reply" || ctx.session != pair.session,
    Error("this operation requires the paired iMessage session"),
  )
  use #(guid, text, thread) <- result.try(
    decode.run(args, {
      use guid <- decode.field("guid", decode.string)
      use text <- decode.field("text", decode.string)
      use thread <- decode.optional_field("thread", False, decode.bool)
      decode.success(#(guid, text, thread))
    })
    |> result.replace_error("reply needs a message reference and text"),
  )
  use <- bool.guard(string.trim(text) == "", Error("reply needs text"))
  case manager.connected(gateway, pair) {
    Error(reason) ->
      ledger.offline_receipt(ctx.storage, pair, guid, text, reason)
      |> result.map(json.string)
    Ok(helper) ->
      delivery.reply(ctx.storage, pair, helper, guid, text, thread)
      |> result.map(json.string)
  }
}
