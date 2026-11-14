//// Sign-ins for HTTP MCP servers that ask for OAuth. The daemon's sign-in
//// flow (`oauth`) runs the browser half; `albedo_mcp_oauth` discovers the
//// server's authorization server, registers albedo with it, and trades the
//// code for tokens it keeps in creds.json.

import albedo/harness/sdk/oauth
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}
import gleam/result

/// The loopback port sign-ins listen on first, so a registration made for
/// its redirect keeps working; a busy port moves to an ephemeral one, which
/// registers again. A client id configured by hand should be registered for
/// `http://127.0.0.1:33418/callback`.
const callback_port = 33_418

/// What discovery found for one server: opaque to Gleam.
type Plan

/// The sign-in for `provider` when it names an MCP server as `mcp:<server>`.
pub fn resolve(
  home: String,
  provider: String,
) -> Option(Result(oauth.Login, String)) {
  case provider {
    "mcp:" <> name -> Some(login(home, name))
    _ -> None
  }
}

/// creds.json with a completed sign-in's credential for `provider`'s server
/// in place, keeping the registration an earlier sign-in made.
pub fn keep(creds: Dynamic, provider: String, credential: Dynamic) -> Dynamic {
  case provider {
    "mcp:" <> name -> native_signed_in(creds, name, credential)
    _ -> creds
  }
}

/// A saved sign-in record with its tokens dropped. What the server asked for
/// and the client it registered stay for the next sign-in.
pub fn signed_out(record: Dynamic) -> Dynamic {
  native_signed_out(record)
}

fn login(home: String, name: String) -> Result(oauth.Login, String) {
  use plan <- result.map(native_discover(home, name))
  oauth.Login(
    "mcp:" <> name,
    "sign in to " <> name,
    "mcp server",
    oauth.Service,
    "mcp:" <> name,
    oauth.Callback("127.0.0.1", callback_port, "/callback", False),
    fn(grant) { native_authorize(plan, grant) },
    fn(grant, code, _progress) {
      native_exchange(plan, grant, code, oauth.callback_issuer())
    },
    fn(credential) { native_account(name, credential) },
    None,
  )
}

@external(erlang, "albedo_mcp_oauth", "discover")
fn native_discover(home: String, name: String) -> Result(Plan, String)

@external(erlang, "albedo_mcp_oauth", "authorize")
fn native_authorize(plan: Plan, grant: oauth.Grant) -> Result(String, String)

@external(erlang, "albedo_mcp_oauth", "exchange")
fn native_exchange(
  plan: Plan,
  grant: oauth.Grant,
  code: String,
  issuer: Option(String),
) -> Result(Dict(String, Dynamic), String)

@external(erlang, "albedo_mcp_oauth", "account")
fn native_account(name: String, credential: Dynamic) -> oauth.Account

@external(erlang, "albedo_mcp_oauth", "signed_in")
fn native_signed_in(
  creds: Dynamic,
  name: String,
  credential: Dynamic,
) -> Dynamic

@external(erlang, "albedo_mcp_oauth", "signed_out")
fn native_signed_out(record: Dynamic) -> Dynamic
