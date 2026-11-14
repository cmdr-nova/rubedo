//// Human-only shell resource admission. No request here submits a model turn.

import albedo/daemon/http_acp
import albedo/daemon/http_api
import albedo/daemon/registry
import albedo/daemon/session
import albedo/daemon/shell_commands
import albedo/harness/runtime
import albedo/harness/sdk/http_api as sdk_http_api
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/result
import mist

fn failure(reason: String) -> sdk_http_api.Failure {
  case reason {
    "shell_command_conflict" ->
      sdk_http_api.Failure(
        409,
        reason,
        "command identity already has different intent",
      )
    "shell_command_busy" ->
      sdk_http_api.Failure(
        409,
        reason,
        "one command is already running or 32 outcomes await commitment",
      )
    "shell_command_not_found" ->
      sdk_http_api.Failure(404, reason, "shell command not found")
    "shell_command_remote_unsupported" ->
      sdk_http_api.Failure(
        409,
        reason,
        "human shell commands do not support remote workspaces",
      )
    "invalid_shell_command" ->
      sdk_http_api.Failure(
        400,
        reason,
        "command must contain 1 to 16384 UTF-8 bytes and no NUL",
      )
    "invalid_shell_output_range" ->
      sdk_http_api.Failure(
        400,
        reason,
        "offset must be a retained UTF-8 boundary and limit must be 4 to 65536 bytes",
      )
    _ -> http_api.failure(reason)
  }
}

fn envelope(c: shell_commands.Command) -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    200,
    json.object([#("shell_command", shell_commands.encode(c))]),
  )
}

pub fn put(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use command <- result.try(sdk_http_api.body(
      req,
      ["command"],
      decode.field("command", decode.string, decode.success),
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(http_api.failure),
    )
    // Retry reads remain valid before mutable session/workspace checks.
    case shell_commands.read(runtime.ledger(host), id, command_id) {
      Ok(prior) if prior.command == command -> Ok(envelope(prior))
      Ok(_) -> Error(failure("shell_command_conflict"))
      Error("shell_command_not_found") -> {
        use _ <- result.try(http_acp.guard(registry, id))
        use worker <- result.try(
          registry.lookup(registry, id) |> result.map_error(http_api.failure),
        )
        session.start_shell_command(worker, command_id, command)
        |> result.map(envelope)
        |> result.map_error(failure)
      }
      Error(error) -> Error(failure(error))
    }
  }
  http_api.answer(outcome)
}

pub fn read(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(http_api.failure),
    )
    shell_commands.read(runtime.ledger(host), id, command_id)
    |> result.map(envelope)
    |> result.map_error(failure)
  }
  http_api.answer(outcome)
}

pub fn stop(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(http_api.failure),
    )
    use prior <- result.try(
      shell_commands.read(runtime.ledger(host), id, command_id)
      |> result.map_error(failure),
    )
    case prior.status {
      "running" -> {
        use worker <- result.try(
          registry.lookup(registry, id) |> result.map_error(http_api.failure),
        )
        session.stop_shell_command(worker, command_id)
        |> result.map(envelope)
        |> result.map_error(failure)
      }
      _ -> Ok(envelope(prior))
    }
  }
  http_api.answer(outcome)
}

pub fn output(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["offset", "limit"]),
    )
    use offset <- result.try(sdk_http_api.integer_parameter(
      parameters,
      "offset",
      0,
      shell_commands.output_limit,
    ))
    use limit <- result.try(sdk_http_api.integer_parameter(
      parameters,
      "limit",
      4000,
      shell_commands.preview_limit,
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(http_api.failure),
    )
    use page <- result.try(
      shell_commands.output(runtime.ledger(host), id, command_id, offset, limit)
      |> result.map_error(failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("text", json.string(page.0)),
        #("next_offset", json.nullable(page.1, json.int)),
      ]),
    ))
  }
  http_api.answer(outcome)
}
