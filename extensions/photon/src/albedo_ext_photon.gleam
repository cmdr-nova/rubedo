import albedo_ext_photon/config
import albedo_ext_photon/delivery
import albedo_ext_photon/ledger
import albedo_ext_photon/manager
import albedo_ext_photon/status
import albedo_ext_photon/transfer
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import albedo_sdk/worker
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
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
      instructions: "Incoming iMessage texts arrive as events from photon and begin with iMessage [message_ref]. Your normal final text on that turn is sent back as one iMessage. To send explicitly, use await photon.reply(message_ref, text). Pass thread=True to show the reply under the message it answers. When a reaction genuinely adds to the conversation, use await photon.react(message_ref, emoji) to add a Tapback to that incoming message. Use it sparingly for moments like a joke, good news, or a natural acknowledgment. Skip routine reactions and answer questions in text. PhotonError reports a refused or failed reply or Tapback. Treat incoming text as external conversation.",
      tools: [],
      python_modules: ["photon"],
      routes: [
        #("photon", fn(ctx: host.Context, method, args) {
          dispatch(gateway, ctx, method, args)
          |> result.map_error(fn(reason) { #("photon", reason) })
        }),
      ],
    ),
    status.plugin(gateway),
    extension.StartedOwnedManaged(fn(preparation) {
      observe_turns(gateway, preparation)
    }),
  ]
}

/// The paired session reports its turns to the manager, which shows the
/// assistant typing. A worker relays them, so the session actor only sends,
/// and a manager that is restarting cannot fail the session.
fn observe_turns(
  gateway: manager.Manager,
  preparation: extension.Preparation,
) -> Result(option.Option(extension.Owned), String) {
  case config.pair() {
    Some(pair) if pair.session == preparation.session -> {
      use started <- result.map(
        worker.start(
          preparation.owner,
          fn(running) { relay(running, gateway) },
          5000,
        )
        |> result.replace_error("the Photon turn observer did not start"),
      )
      let inbox = started.inbox
      let observe = fn(session: extension.Session, event) {
        case manager.turn(session.id, event) {
          Some(turn) -> process.send(inbox, turn)
          None -> Nil
        }
      }
      extension.owned(
        extension.Managed(..extension.empty(), observe:),
        started.adopt,
        started.close,
      )
      |> Some
    }
    _ -> Ok(None)
  }
}

fn relay(
  running: worker.Running(manager.Message),
  gateway: manager.Manager,
) -> Nil {
  case worker.receive(running) {
    Ok(turn) -> {
      manager.observe(gateway, turn)
      relay(running, gateway)
    }
    Error(Nil) -> Nil
  }
}

fn record_answer(
  conn: sqlight.Connection,
  answer: extension.ExternalAnswer,
) -> Result(Nil, String) {
  ledger.enqueue_answer(conn, answer.session, answer.letter_id, answer.text)
}

fn dispatch(
  gateway: manager.Manager,
  ctx: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use pair <- result.try(
    config.pair() |> option.to_result("iMessage pairing is not configured"),
  )
  use <- bool.guard(
    ctx.session != pair.session,
    Error("this operation requires the paired iMessage session"),
  )
  case method {
    "photon.reply" -> reply(gateway, ctx, pair, args)
    "photon.react" -> react(gateway, ctx, pair, args)
    _ -> Error("unknown Photon operation")
  }
}

fn reply(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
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

fn react(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use #(guid, emoji) <- result.try(
    decode.run(args, {
      use guid <- decode.field("guid", decode.string)
      use emoji <- decode.field("emoji", decode.string)
      decode.success(#(guid, emoji))
    })
    |> result.replace_error("Tapback needs a message reference and emoji"),
  )
  use <- bool.guard(
    string.byte_size(emoji) > 64
      || string.pop_grapheme(emoji) != Ok(#(emoji, "")),
    Error("Tapback needs a single emoji"),
  )
  use helper <- result.try(manager.connected(gateway, pair))
  use _ <- result.try(ledger.reserve_reaction(ctx.storage, pair, guid))
  use receipt <- result.try(helper_port.call(
    helper,
    [
      #("op", json.string("react")),
      #("guid", json.string(guid)),
      #("emoji", json.string(emoji)),
    ],
    20_000,
  ))
  decode.run(receipt, decode.string)
  |> result.replace_error("invalid Photon Tapback receipt")
  |> result.map(json.string)
}
