//// Cross-session memory for conversations enrolled with Honcho.

import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/delivery
import albedo_ext_honcho/discord
import albedo_ext_honcho/ledger
import albedo_ext_honcho/operator
import albedo_ext_honcho/sign_in
import albedo_ext_honcho/worker
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import albedo_sdk/storage
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import sqlight

pub const uses = [capability.Selection, capability.History, capability.Sessions]

pub fn memory_manager() -> worker.Manager {
  worker.new()
}

pub fn wake_discord(manager: worker.Manager, session: String) -> Nil {
  worker.wake_discord(manager, session)
}

pub fn capture_discord(
  db: storage.Storage,
  conn: sqlight.Connection,
  enabled_by_default: Bool,
  attachment: ledger.Lookup,
  session: String,
  bot: String,
  author: String,
  channel: String,
  message: String,
  content: String,
  question: Option(String),
  created_at: Option(String),
) -> Result(Bool, String) {
  discord.capture(
    db,
    conn,
    enabled_by_default,
    attachment,
    discord.Event(
      session:,
      bot:,
      author:,
      channel:,
      message:,
      content:,
      question:,
      created_at:,
    ),
  )
}

pub fn with_discord(
  manager: worker.Manager,
  attachment: ledger.Lookup,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> extension.Extension {
  definition(fn(host) { start(host, manager, attachment, allowed, reply) })
}

pub fn extension() -> extension.Extension {
  definition(fn(host) {
    start(
      host,
      memory_manager(),
      fn(_, _) { Ok(#(None, "")) },
      fn(_, _, _, _, _, _) { Ok(False) },
      fn(_, _, _, _, _) { Error("Discord is unavailable") },
    )
  })
}

fn definition(
  start: fn(extension.Startup) -> Result(List(extension.Started), String),
) -> extension.Extension {
  extension.Extension(
    "honcho",
    "Recall and sync conversation memory with Honcho.",
    [],
    [
      extension.SettingsPlugin(config.declaration()),
      extension.LoginPlugin(sign_in.login()),
      extension.StartupPlugin(start),
      ..delivery.plugins()
    ],
    fn(setup) { delivery.initialise(setup.storage) },
    tables: delivery.tables,
    uses:,
  )
}

fn start(
  host: extension.Startup,
  manager: worker.Manager,
  attachment: ledger.Lookup,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> Result(List(extension.Started), String) {
  let selection = host.selection
  let enabled_by_default = fn() { selection.enabled_by_default("honcho") }
  use started <- result.map(
    delivery.start(
      host,
      manager,
      attachment,
      allowed,
      reply,
      enabled_by_default,
      fn(ctx, event) { recall(enabled_by_default, attachment, ctx, event) },
    ),
  )
  [
    extension.StartedTool(instructions, [], ["honcho"], [
      #("honcho", fn(ctx, method, args) {
        ask(enabled_by_default, attachment, ctx, method, args)
      }),
    ]),
    ..started
  ]
}

fn recall(
  enabled_by_default: fn() -> Bool,
  attachment: ledger.Lookup,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  case event {
    hook.Prompted(_, Some(query)) -> {
      let answer =
        delivery.owner_query(
          ledger.Access(context.storage, enabled_by_default, attachment),
          context.session,
          fn(dest, _, check) { client.representation(dest, query, check) },
        )
      case answer {
        Ok(text) if text != "" ->
          hook.Verdict(..hook.proceed, context: [recall_note(text)])
        _ -> hook.proceed
      }
    }
    _ -> hook.proceed
  }
}

/// Drops a trailing statement time when the observation header already shows
/// the same UTC date and minute. Honcho sends these observations as Markdown.
pub fn recall_note(representation: String) -> String {
  let header =
    "^([ \\t]*(?:[0-9]+\\. )?\\[([0-9]{4}-[0-9]{2}-[0-9]{2}) "
    <> "([0-9]{2}:[0-9]{2}):[0-9]{2}\\] [^\\r\\n]+)"
  let pattern = header <> " \\(stated on \\2 at \\3\\)([.!?]?[ \\t]*\\r?)$"
  let assert Ok(re) = regexp.from_string(pattern)
  representation
  |> string.split("\n")
  |> list.map(fn(line) {
    case string.contains(line, " (stated on ") {
      False -> line
      True ->
        case regexp.scan(re, line) {
          [regexp.Match(submatches: [Some(observation), _, _, ending], ..)] ->
            observation <> option.unwrap(ending, "")
          _ -> line
        }
    }
  })
  |> string.join("\n")
}

fn ask(
  enabled_by_default: fn() -> Bool,
  attachment: ledger.Lookup,
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  let access = ledger.Access(context.storage, enabled_by_default, attachment)
  let answer = case method {
    "honcho.status" -> operator.details(access, context.session)
    _ -> {
      use query <- result.try(
        decode.run(
          args,
          decode.field("question", decode.string, decode.success),
        )
        |> result.replace_error("expected a question"),
      )
      case method, string.trim(query) {
        "honcho.ask", "" -> Error("expected a nonempty question")
        "honcho.ask", question -> {
          delivery.owner_query(access, context.session, fn(dest, remote, check) {
            // A session without a delivered turn has no remote session yet.
            case client.chat(dest, remote, question, check) {
              Error(client.Absent(_) as missing) -> {
                use binding <- result.try(
                  ledger.current(access, context.session)
                  |> result.map_error(client.Refused),
                )
                case binding.last_delivery {
                  0 -> {
                    use _ <- result.try(client.ensure(dest, remote, check))
                    client.chat(dest, remote, question, check)
                  }
                  _ -> Error(missing)
                }
              }
              answer -> answer
            }
          })
          |> result.map(json.string)
        }
        _, _ -> Error("unknown Honcho operation")
      }
    }
  }
  result.map_error(answer, fn(reason) { #("honcho", reason) })
}

pub const instructions =
  "Use await honcho.ask(question) for questions about this conversation, the user's remembered preferences or earlier conversations. It sends the current Honcho session with the question. Use await honcho.status() to check this session's enrollment, pending delivery count, last delivery and pause reason before concluding a memory is missing. Catch HonchoError if a lookup fails."
