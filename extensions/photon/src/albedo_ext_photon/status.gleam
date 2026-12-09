//// The local operator checks this before sending the first text.

import albedo_ext_photon/config
import albedo_ext_photon/manager
import albedo_sdk/extension
import albedo_sdk/http_api as api
import gleam/http
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn plugin(gateway: manager.Manager) -> extension.Started {
  extension.StartedService(
    extension.Service(
      fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
      fn(_, path, req, _) {
        let response = {
          use _ <- result.try(api.accepts_json(req))
          use _ <- result.try(api.parameters(req, []))
          case path, req.method {
            ["status"], http.Get -> {
              let #(session, ready) = current_status(gateway)
              Ok(api.reply(
                200,
                json.object([
                  #("session", json.nullable(session, json.string)),
                  #("ready", json.bool(ready)),
                ]),
              ))
            }
            ["status"], _ ->
              Error(api.Failure(
                405,
                "method_not_allowed",
                "Photon status requires GET",
              ))
            _, _ ->
              Error(api.Failure(404, "not_found", "Photon route not found"))
          }
        }
        case response {
          Ok(reply) -> reply
          Error(reason) -> api.fail(reason)
        }
      },
    ),
  )
}

fn current_status(gateway: manager.Manager) -> #(Option(String), Bool) {
  case config.pair() {
    Some(pair) -> #(
      Some(pair.session),
      result.is_ok(manager.connected(gateway, pair)),
    )
    None -> #(None, False)
  }
}
