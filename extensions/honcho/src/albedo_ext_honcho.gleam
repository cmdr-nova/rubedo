//// Cross-session memory for conversations enrolled with Honcho.

import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/delivery
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

pub const uses = [capability.Selection, capability.History, capability.Sessions]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "honcho",
    "Recall and sync conversation memory with Honcho.",
    [],
    list.append(
      [
        extension.SettingsPlugin(config.declaration()),
        extension.ToolPlugin(
          "Use await honcho.ask(question) for questions about the user's remembered preferences or earlier conversations. Catch HonchoError if the lookup fails.",
          [],
          ["honcho"],
          [#("honcho", ask)],
        ),
      ],
      delivery.plugins(recall),
    ),
    fn(setup) { delivery.initialise(setup.storage) },
    tables: delivery.tables,
    uses:,
  )
}

fn recall(context: hook.Context, event: hook.Event) -> hook.Verdict {
  case event {
    hook.Prompted(_, Some(query)) -> {
      let answer = {
        use #(destination, check) <- result.try(delivery.destination(
          context.storage,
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
          context.storage,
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
