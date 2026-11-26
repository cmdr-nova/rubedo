//// Sign in to Honcho from any Albedo client. Honcho's OAuth client is
//// `hermes-agent` for every surface, and its authorization server offers a
//// device grant, so a daemon on another host can sign in: the client shows
//// a code, the person confirms it in their browser, and the daemon polls
//// for the grant. The completed credential is kept under `honcho` in
//// creds.json in the shape the OAuth module refreshes, not as a provider
//// account.

import albedo_clock
import albedo_ext_honcho/config
import albedo_ext_honcho/oauth as honcho_auth
import albedo_sdk/oauth
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const client_id = "hermes-agent"

/// The sign-in for `provider` when it is Honcho's.
pub fn resolve(
  _home: String,
  provider: String,
) -> Option(Result(oauth.Login, String)) {
  case provider {
    "honcho" -> Some(Ok(login()))
    _ -> None
  }
}

/// creds.json with a completed Honcho sign-in's credential in place of the
/// saved `honcho` section. Other sections are kept.
pub fn keep(creds: Dynamic, provider: String, credential: Dynamic) -> Dynamic {
  case provider {
    "honcho" -> {
      let document =
        decode.run(creds, decode.dict(decode.string, decode.dynamic))
        |> result.unwrap(dict.new())
      let section =
        decode.run(credential, decode.dict(decode.string, decode.dynamic))
        |> result.unwrap(dict.new())
      document
      |> dict.insert("honcho", to_dynamic(section))
      |> to_dynamic
    }
    _ -> creds
  }
}

fn login() -> oauth.Login {
  oauth.Login(
    "honcho",
    "sign in to honcho",
    "conversation memory",
    oauth.Service,
    "honcho",
    oauth.device(device_flow),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("Honcho sign-in uses a device code") },
    account,
    None,
  )
}

fn device_flow() -> oauth.DeviceFlow {
  let endpoint = config.endpoint()
  oauth.DeviceFlow(
    server: endpoint,
    code_path: "/oauth/device_authorization",
    token_path: "/oauth/token",
    payload: oauth.Form(
      code: [#("client_id", client_id), #("scope", "write")],
      token: [
        #("client_id", client_id),
        #("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
      ],
    ),
    headers: [#("accept", "application/json")],
    progress: "Waiting for authorization in your browser…",
    instructions: fn(code, url) {
      "Open " <> url <> " and confirm code " <> code <> " to sign in to Honcho."
    },
    credential: fn(tokens) {
      honcho_auth.granted(
        tokens,
        client_id,
        endpoint <> "/oauth/token",
        albedo_clock.system_ms() / 1000,
      )
      |> result.map(honcho_auth.encode)
    },
  )
}

fn account(_credential: Dynamic) -> oauth.Account {
  let detail = case config.load() {
    Ok(dest) -> dest.workspace <> " · " <> dest.human
    Error(_) -> "conversation memory"
  }
  oauth.account("honcho", "Honcho", detail, False)
}

fn to_dynamic(values: Dict(String, Dynamic)) -> Dynamic {
  values
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}
