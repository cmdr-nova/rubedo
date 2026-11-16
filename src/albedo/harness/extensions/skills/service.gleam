//// The skills a session loaded, served to clients and drawn as a sidebar.

import albedo/harness/extensions/skills/loads
import albedo/harness/sdk/extension
import albedo/harness/sdk/http_api as api
import albedo/harness/sdk/page
import albedo/harness/sdk/skills/catalog
import albedo/harness/sdk/storage
import gleam/http.{Get}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/result
import gleam/uri
import mist

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  case req.method, path {
    Get, ["loads"] -> {
      use query <- result.try(api.parameters(req, ["session_id"]))
      use session <- result.try(
        list.key_find(query, "session_id")
        |> result.replace_error(api.invalid("session_id is required")),
      )
      use items <- result.try(
        loads.list(daemon.storage, session)
        |> result.map_error(api.Failure(503, "storage_failed", _)),
      )
      Ok(api.reply(
        200,
        json.object([#("items", json.array(items, loads.to_json))]),
      ))
    }
    _, ["loads"] ->
      Error(api.Failure(405, "method_not_allowed", "skill loads are read-only"))
    _, _ -> Error(api.Failure(404, "not_found", "skills resource not found"))
  }
}

/// The skills the session loaded, first loaded first, each with where it
/// was found.
pub fn sidebar(
  handle: storage.Storage,
  session: String,
  _workspace: String,
) -> Result(page.Glance, String) {
  use items <- result.try(loads.list(handle, session))
  Ok(page.Glance(
    "skills",
    list.map(items, fn(item) {
      page.Row(
        item.load.name,
        item.load.name,
        catalog.scope_name(item.load.scope),
        page.Muted,
        item.load.source,
      )
    }),
  ))
}

pub fn resource_url(session: String, _workspace: String) -> String {
  "/extensions/skills/loads?session_id=" <> uri.percent_encode(session)
}
