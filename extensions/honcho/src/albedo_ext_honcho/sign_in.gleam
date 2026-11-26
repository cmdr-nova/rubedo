//// Sign in to Honcho from any Albedo client. Honcho's OAuth client is
//// `hermes-agent` for every surface, and its authorization server offers a
//// device grant, so a daemon on another host can sign in: the client shows
//// a code, the person confirms it in their browser, and the daemon polls
//// for the grant. The sign-in is a listed `LoginPlugin`, so the Accounts
//// pages offer it like other service sign-ins. Its credential is saved as
//// an account under `honcho`, carrying the fields the OAuth module
//// refreshes.

import albedo_clock
import albedo_ext_honcho/config
import albedo_ext_honcho/oauth as honcho_auth
import albedo_sdk/oauth
import gleam/dynamic.{type Dynamic}
import gleam/option.{None}
import gleam/result

const client_id = "hermes-agent"

/// The Honcho sign-in offered in client Accounts pages.
pub fn login() -> oauth.Login {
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
