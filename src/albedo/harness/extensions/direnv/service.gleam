//// `/extensions/direnv/folders`: what a workspace's .envrc is and whether its
//// sessions' jobs load it. GET reads it; PUT records the person's choice, and
//// a choice to load first lets direnv trust the file as it is now.

import albedo/daemon/http_api as api
import albedo/harness/client_api
import albedo/harness/extension
import albedo/harness/extensions/direnv/folder.{type Folder, Ignore, Load}
import albedo/harness/location
import gleam/dynamic/decode
import gleam/http.{Get, Put}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case dispatch(daemon, path, req) {
    Ok(response) -> response
    Error(error) -> api.fail(error)
  }
}

fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use events <- result.try(api.wants_events(req))
  use _ <- result.try(case events {
    True -> Error(api.Failure(406, "not_acceptable", "direnv uses JSON"))
    False -> Ok(Nil)
  })
  use query <- result.try(api.parameters(req, ["workspace"]))
  use workspace <- result.try(
    list.key_find(query, "workspace")
    |> result.replace_error(api.invalid("workspace is required"))
    |> result.try(workspace),
  )
  case req.method, path {
    Get, ["folders"] ->
      Ok(api.reply(
        200,
        representation(folder.observe(daemon.ledger, workspace)),
      ))
    Put, ["folders"] -> {
      use choice <- result.try(
        api.body(req, ["choice"], {
          use choice <- decode.field("choice", decode.string)
          case folder.parse_choice(choice) {
            Ok(choice) -> decode.success(choice)
            Error(_) -> decode.failure(Ignore, "load or ignore")
          }
        }),
      )
      let observed = folder.observe(daemon.ledger, workspace)
      use _ <- result.try(case choice {
        Load ->
          folder.allow(observed)
          |> result.map_error(fn(said) {
            case observed.envrc {
              None -> api.Failure(409, "no_envrc", said)
              Some(_) -> api.Failure(503, "direnv_failed", said)
            }
          })
        Ignore -> Ok(Nil)
      })
      use _ <- result.try(
        folder.choose(daemon.ledger, workspace, choice)
        |> result.map_error(api.Failure(503, "storage_failed", _)),
      )
      Ok(api.reply(
        200,
        representation(folder.observe(daemon.ledger, workspace)),
      ))
    }
    _, ["folders"] ->
      Error(api.Failure(405, "method_not_allowed", "unsupported direnv method"))
    _, _ -> Error(api.Failure(404, "not_found", "direnv resource not found"))
  }
}

fn workspace(text: String) -> Result(String, api.Failure) {
  use _ <- result.try(case string.byte_size(text) <= 4096 {
    True -> Ok(Nil)
    False -> Error(api.invalid("workspace exceeds its byte limit"))
  })
  location.parse(text)
  |> result.map(location.to_string)
  |> result.map_error(api.invalid)
}

fn representation(folder: Folder) -> json.Json {
  json.object([
    #("workspace", json.string(folder.workspace)),
    #("envrc", json.nullable(folder.envrc, json.string)),
    #("allowed", json.bool(folder.allowed)),
    #(
      "choice",
      json.nullable(option.map(folder.choice, folder.choice_name), json.string),
    ),
    #("ask", json.bool(folder.ask(folder))),
    #("problem", json.nullable(folder.problem, json.string)),
    #("page", client_api.page(page(folder))),
  ])
}

/// What `/direnv` shows: the file, what happens with it, and the two choices.
fn page(folder: Folder) -> client_api.Page {
  let #(badge, tone, detail) = case folder.choice, folder.allowed {
    Some(Load), True -> #(
      "loads",
      "active",
      "run() jobs in this folder start in its environment",
    )
    Some(Load), False -> #(
      "changed",
      "warning",
      "it changed since you allowed it, so jobs start without it until you load it again",
    )
    Some(Ignore), _ -> #("ignored", "muted", "jobs start without it")
    None, _ -> #(
      "not chosen",
      "warning",
      "jobs start without it until you choose",
    )
  }
  let summary = case folder.envrc {
    Some(_) -> badge
    None -> option.unwrap(folder.problem, "no .envrc")
  }
  client_api.Page(
    title: "direnv",
    summary: summary,
    empty_state: option.unwrap(folder.problem, "no .envrc in this folder"),
    glance: None,
    actions: case folder.envrc {
      Some(envrc) -> [
        choice_action(
          folder.workspace,
          Load,
          "ctrl+t",
          Some(
            "Allow "
            <> envrc
            <> " in direnv and load it for every session here?",
          ),
        ),
        choice_action(folder.workspace, Ignore, "ctrl+x", None),
      ]
      None -> []
    },
    rows: case folder.envrc {
      Some(envrc) -> [
        client_api.PageRow(
          id: "envrc",
          text: envrc,
          badge: Some(badge),
          tone: tone,
          detail: Some(detail),
          resource: json.object([]),
        ),
      ]
      None -> []
    },
  )
}

fn choice_action(
  workspace: String,
  choice: folder.Choice,
  key: String,
  confirmation: option.Option(String),
) -> client_api.Action {
  let name = folder.choice_name(choice)
  client_api.Action(
    id: name,
    label: name,
    keyboard_hint: key,
    confirmation: confirmation,
    fields: [],
    operation: client_api.Operation(
      ..client_api.operation_defaults(
        "putDirenvFolder",
        Put,
        "/extensions/direnv/folders",
        200,
      ),
      query: [#("workspace", client_api.Literal(json.string(workspace)))],
      body: [#("/choice", client_api.Literal(json.string(name)))],
    ),
  )
}
