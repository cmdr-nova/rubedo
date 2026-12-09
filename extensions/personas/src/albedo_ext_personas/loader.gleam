//// Read-only host callbacks used by the Python prompt-value bindings.

import albedo_ext_personas/ledger
import albedo_sdk/host
import albedo_sdk/location
import albedo_sdk/personas as persona_catalog
import albedo_sdk/prompts
import albedo_sdk/rpc
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleam/string

pub fn personas(
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let catalog = ledger.reader(context.storage)
  case method {
    "personas.list" -> {
      use workspace <- result.try(workspace(args, context.workspace))
      use entries <- result.try(
        catalog.list_metadata(workspace)
        |> result.map_error(persona_failure),
      )
      Ok(json.array(entries, persona_catalog.encode_metadata))
    }
    "personas.load" -> {
      use #(id, workspace) <- result.try(
        rpc.args(
          args,
          ["id", "workspace"],
          {
            use id <- decode.field("id", decode.string)
            use workspace <- decode.optional_field(
              "workspace",
              context.workspace,
              decode.string,
            )
            decode.success(#(id, workspace))
          },
          #("invalid", "id must be a string"),
        ),
      )
      use _ <- result.try(valid_workspace(workspace))
      use definition <- result.try(
        catalog.get(workspace, id)
        |> result.map_error(persona_failure),
      )
      let value = persona_catalog.to_prompts(definition)
      Ok(prompts.encode(value))
    }
    _ -> Error(#("not_found", "unknown personas operation"))
  }
}

fn workspace(
  args: Dynamic,
  fallback: String,
) -> Result(String, #(String, String)) {
  use value <- result.try(
    rpc.args(
      args,
      ["workspace"],
      decode.optional_field(
        "workspace",
        fallback,
        decode.string,
        decode.success,
      ),
      #("invalid", "workspace must be a string or omitted"),
    ),
  )
  use _ <- result.try(valid_workspace(value))
  Ok(value)
}

fn valid_workspace(value: String) -> Result(Nil, #(String, String)) {
  use <- bool.guard(
    when: string.code_unit_size(value) > 4096,
    return: Error(#("invalid", "workspace exceeds 4096 UTF-8 bytes")),
  )
  case value {
    "" -> Ok(Nil)
    _ ->
      location.parse(value)
      |> result.map(fn(_) { Nil })
      |> result.map_error(fn(reason) { #("invalid", reason) })
  }
}

fn persona_failure(failure: persona_catalog.Error) -> #(String, String) {
  case failure {
    persona_catalog.Invalid(reason) -> #("invalid", reason)
    persona_catalog.NotFound -> #("not_found", "persona not found")
    persona_catalog.Storage(reason) -> #("unavailable", reason)
  }
}
