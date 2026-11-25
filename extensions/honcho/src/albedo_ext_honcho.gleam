//// Cross-session memory for conversations enrolled with Honcho.

import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/delivery
import albedo_ext_honcho/ledger
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{Some}
import gleam/result
import gleam/string

pub const uses = [capability.Selection, capability.History, capability.Sessions]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "honcho",
    "Recall and sync conversation memory with Honcho.",
    [],
    [
      extension.SettingsPlugin(config.declaration()),
      extension.StartupPlugin(start),
      ..delivery.plugins()
    ],
    fn(setup) { delivery.initialise(setup.storage) },
    tables: delivery.tables,
    uses:,
  )
}

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  let selection = host.selection
  let enabled_by_default = fn() { selection.enabled_by_default("honcho") }
  use started <- result.map(
    delivery.start(host, enabled_by_default, fn(ctx, event) {
      recall(enabled_by_default, ctx, event)
    }),
  )
  [
    extension.StartedTool(
      "Use await honcho.ask(question) for questions about the user's remembered preferences or earlier conversations. Catch HonchoError if the lookup fails.",
      [],
      ["honcho"],
      [
        #("honcho", fn(ctx, method, args) {
          ask(enabled_by_default, ctx, method, args)
        }),
      ],
    ),
    ..started
  ]
}

fn recall(
  enabled_by_default: fn() -> Bool,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  case event {
    hook.Prompted(_, Some(query)) -> {
      let answer = {
        use #(destination, check) <- result.try(delivery.destination(
          ledger.Access(context.storage, enabled_by_default),
          context.session,
        ))
        client.representation(destination, query, check)
        |> result.map_error(client.describe)
      }
      case answer {
        Ok(text) if text != "" -> hook.Verdict(..hook.proceed, context: [text])
        _ -> hook.proceed
      }
    }
    _ -> hook.proceed
  }
}

fn ask(
  enabled_by_default: fn() -> Bool,
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  let answer = {
    use query <- result.try(
      decode.run(args, decode.field("question", decode.string, decode.success))
      |> result.replace_error("expected a question"),
    )
    case method, string.trim(query) {
      "honcho.ask", "" -> Error("expected a nonempty question")
      "honcho.ask", question -> {
        use #(destination, check) <- result.try(delivery.destination(
          ledger.Access(context.storage, enabled_by_default),
          context.session,
        ))
        client.chat(destination, question, check)
        |> result.map_error(client.describe)
        |> result.map(json.string)
      }
      _, _ -> Error("unknown Honcho operation")
    }
  }
  result.map_error(answer, fn(reason) { #("honcho", reason) })
}
