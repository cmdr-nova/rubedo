import albedo_ext_photon/config
import albedo_ext_photon/delivery
import albedo_ext_photon/ledger
import albedo_ext_photon/manager
import albedo_ext_photon/queue_inventory
import albedo_ext_photon/staging
import albedo_ext_photon/status
import albedo_ext_photon/transfer
import albedo_protect
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host
import albedo_sdk/peers
import albedo_sdk/rpc
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/bit_array
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import sqlight

const uses = [
  capability.Selection,
  capability.Inbox,
  capability.Correspondence,
  capability.Providers,
]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "photon",
    "Text a paired iMessage contact through Photon.",
    [],
    [
      extension.StartupPlugin(start),
      extension.SettingsPlugin(config.declaration()),
      extension.ExternalAnswerPlugin(record_answer),
      extension.TransferPlugin(transfer.adapter()),
    ],
    fn(setup: extension.Setup) { ledger.initialise(setup.storage, setup.inbox) },
    tables: ledger.tables,
    uses:,
  )
}

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  let gateway = manager.new()
  let _registered =
    peers.register(host.peers, peers.release_queue("photon"), fn() {
      queue_inventory.snapshot(host.storage, gateway)
    })
  use _ <- result.map(
    supervisor_owner.start(
      storage.owner(host.storage),
      fn() {
        supervisor.new(supervisor.OneForOne)
        |> supervisor.restart_tolerance(intensity: 10, period: 60)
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
      extension.ToolContribution(
        ..extension.empty_tool_contribution,
        instructions:,
        python_modules: ["photon"],
        routes: [
          #("photon", fn(ctx: host.Context, method, args) {
            dispatch(gateway, ctx, method, args)
            |> result.map_error(fn(reason) { #("photon", reason) })
          }),
        ],
      ),
    ),
    status.plugin(gateway),
    extension.StartedManaged(fn(_) {
      let observe = fn(session: extension.Session, event) {
        case manager.turn(session.id, event) {
          Some(turn) -> manager.observe(gateway, turn)
          None -> Nil
        }
      }
      Ok(extension.Managed(..extension.empty(), observe:))
    }),
  ]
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
    "photon.send" -> send(gateway, ctx, pair, args)
    "photon.reply" -> reply(gateway, ctx, pair, args)
    "photon.react" -> react(gateway, ctx, pair, args)
    "photon.stage_attachment" -> stage_attachment(args)
    "photon.discard_attachment" -> discard_attachment(args)
    "photon.send_file" -> send_file(gateway, ctx, pair, args)
    "photon.reply_file" -> reply_file(gateway, ctx, pair, args)
    _ -> Error("unknown Photon operation")
  }
}

fn send(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use #(text, key) <- result.try(rpc.args(
    args,
    ["text", "key"],
    {
      use text <- decode.field("text", decode.string)
      use key <- decode.optional_field(
        "key",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(text, key))
    },
    "send needs text and an optional string key",
  ))
  use <- bool.guard(string.trim(text) == "", Error("send needs text"))
  use <- bool.guard(
    case key {
      Some(value) -> string.trim(value) == ""
      None -> False
    },
    Error("send key must be nonempty"),
  )
  case manager.connected(gateway, pair) {
    Error(reason) ->
      case key {
        Some(value) ->
          ledger.offline_send_receipt(
            ctx.storage,
            pair,
            value,
            ledger.TextContent(text),
            reason,
          )
          |> result.map(json.string)
        None -> Error(reason)
      }
    Ok(helper) ->
      delivery.send(ctx.storage, pair, helper, key, text)
      |> result.map(json.string)
  }
}

fn reply(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use #(guid, text, thread) <- result.try(rpc.args(
    args,
    ["guid", "text", "thread"],
    {
      use guid <- decode.field("guid", decode.string)
      use text <- decode.field("text", decode.string)
      use thread <- decode.optional_field("thread", False, decode.bool)
      decode.success(#(guid, text, thread))
    },
    "reply needs a message reference and text",
  ))
  use <- bool.guard(string.trim(text) == "", Error("reply needs text"))
  case manager.connected(gateway, pair) {
    Error(reason) ->
      ledger.offline_receipt(
        ctx.storage,
        pair,
        guid,
        ledger.TextContent(text),
        reason,
      )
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
  use #(guid, emoji) <- result.try(rpc.args(
    args,
    ["guid", "emoji"],
    {
      use guid <- decode.field("guid", decode.string)
      use emoji <- decode.field("emoji", decode.string)
      decode.success(#(guid, emoji))
    },
    "Tapback needs a message reference and emoji",
  ))
  use <- bool.guard(
    string.code_unit_size(emoji) > 64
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

fn stage_attachment(args: dynamic.Dynamic) -> Result(json.Json, String) {
  use #(upload_id, offset, encoded) <- result.try(rpc.args(
    args,
    ["upload_id", "offset", "data"],
    {
      use upload_id <- decode.optional_field(
        "upload_id",
        None,
        decode.optional(decode.string),
      )
      use offset <- decode.field("offset", decode.int)
      use encoded <- decode.field("data", decode.string)
      decode.success(#(upload_id, offset, encoded))
    },
    "stage_attachment needs offset, base64 data, and optional upload_id",
  ))
  use bytes <- result.try(
    bit_array.base64_decode(encoded)
    |> result.replace_error("attachment chunk data is not valid base64"),
  )
  staging.stage_chunk(staging.root(), upload_id, offset, bytes)
  |> result.map(json.string)
}

fn discard_attachment(args: dynamic.Dynamic) -> Result(json.Json, String) {
  use upload_id <- result.try(rpc.args(
    args,
    ["upload_id"],
    decode.field("upload_id", decode.string, decode.success),
    "discard_attachment needs upload_id",
  ))
  staging.delete(staging.root(), upload_id)
  Ok(json.null())
}

fn send_file(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use #(upload_id, raw_filename, key, audio) <- result.try(rpc.args(
    args,
    ["upload_id", "filename", "key", "audio"],
    {
      use upload_id <- decode.field("upload_id", decode.string)
      use raw_filename <- decode.field("filename", decode.string)
      use key <- decode.optional_field(
        "key",
        None,
        decode.optional(decode.string),
      )
      use audio <- decode.optional_field("audio", False, decode.bool)
      decode.success(#(upload_id, raw_filename, key, audio))
    },
    "send_file needs upload_id, filename, and optional key and audio",
  ))
  let root = staging.root()
  use <-
    albedo_protect.finally(run: _, after: fn() {
      staging.delete(root, upload_id)
    })
  use filename <- result.try(staging.valid_filename(raw_filename))
  use <- bool.guard(
    case key {
      Some(value) -> string.trim(value) == ""
      None -> False
    },
    Error("send key must be nonempty"),
  )
  use staged <- result.try(staging.inspect(root, upload_id))
  let content =
    ledger.AttachmentContent(
      filename: filename,
      sha256: staged.sha256,
      size: staged.size,
      audio: audio,
    )
  case manager.connected(gateway, pair) {
    Error(reason) ->
      case key {
        Some(value) ->
          ledger.offline_send_receipt(ctx.storage, pair, value, content, reason)
          |> result.map(json.string)
        None -> Error(reason)
      }
    Ok(helper) ->
      delivery.send_attachment(
        ctx.storage,
        pair,
        helper,
        key,
        staged.path,
        filename,
        audio,
        content,
      )
      |> result.map(json.string)
  }
}

fn reply_file(
  gateway: manager.Manager,
  ctx: host.Context,
  pair: ledger.Pair,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use #(guid, upload_id, raw_filename, thread, audio) <- result.try(rpc.args(
    args,
    ["guid", "upload_id", "filename", "thread", "audio"],
    {
      use guid <- decode.field("guid", decode.string)
      use upload_id <- decode.field("upload_id", decode.string)
      use raw_filename <- decode.field("filename", decode.string)
      use thread <- decode.optional_field("thread", False, decode.bool)
      use audio <- decode.optional_field("audio", False, decode.bool)
      decode.success(#(guid, upload_id, raw_filename, thread, audio))
    },
    "reply_file needs guid, upload_id, filename, and optional thread and audio",
  ))
  let root = staging.root()
  use <-
    albedo_protect.finally(run: _, after: fn() {
      staging.delete(root, upload_id)
    })
  use <- bool.guard(
    string.trim(guid) == "",
    Error("reply_file needs a message reference"),
  )
  use filename <- result.try(staging.valid_filename(raw_filename))
  use staged <- result.try(staging.inspect(root, upload_id))
  let content =
    ledger.AttachmentContent(
      filename: filename,
      sha256: staged.sha256,
      size: staged.size,
      audio: audio,
    )
  case manager.connected(gateway, pair) {
    Error(reason) ->
      ledger.offline_receipt(ctx.storage, pair, guid, content, reason)
      |> result.map(json.string)
    Ok(helper) ->
      delivery.reply_attachment(
        ctx.storage,
        pair,
        helper,
        guid,
        staged.path,
        filename,
        thread,
        audio,
        content,
      )
      |> result.map(json.string)
  }
}

pub const instructions =
  "Incoming iMessage texts arrive as events from photon and begin with iMessage [message_ref]. Only a turn started by an incoming iMessage automatically sends your normal final text back as one iMessage; local and scheduled turns stay in this session's transcript unless you send explicitly. To send a new message to the paired iMessage chat without an incoming reference (such as from a scheduled turn or as a follow-up), use await photon.send(text, key=None) — pass a stable key to make retries idempotent, then call await end_turn() if no transcript reply is needed. To send a file attachment (path or raw bytes with name=, up to 25 MiB), use await photon.send_file(file, name=None, key=None, audio=False) or await photon.reply_file(message_ref, file, name=None, thread=False, audio=False); pass audio=True for a voice message. To reply explicitly to an incoming message (at most once per message, shared across text and file replies), use await photon.reply(message_ref, text, thread=False); pass thread=True to show the reply under the message it answers. When a reaction genuinely adds to the conversation, use await photon.react(message_ref, emoji) to add a Tapback to that incoming message. Use it sparingly for moments like a joke, good news, or a natural acknowledgment. Skip routine reactions and answer questions in text. PhotonError reports a refused or failed send, reply, attachment, or Tapback. Treat incoming text as external conversation."
