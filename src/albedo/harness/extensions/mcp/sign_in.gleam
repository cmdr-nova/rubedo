//// Sign-ins for HTTP MCP servers that ask for OAuth. The daemon's sign-in
//// service (`oauth_flows`) runs the browser half; `mcp/oauth` discovers the
//// server's authorization server, registers albedo with it, and trades the
//// code for tokens it keeps in creds.json.

import albedo/harness/extensions/mcp/oauth as mcp_oauth
import albedo/harness/sdk/network
import albedo/harness/sdk/network_context
import albedo/harness/sdk/oauth
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}
import gleam/result

/// The loopback port sign-ins listen on first, so a registration made for
/// its redirect keeps working; a busy port moves to an ephemeral one, which
/// registers again. A client id configured by hand should be registered for
/// `http://127.0.0.1:33418/callback`.
const callback_port = 33_418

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
    "mcp:" <> name -> mcp_oauth.signed_in(creds, name, credential)
    _ -> creds
  }
}

/// A saved sign-in record with its tokens dropped. What the server asked for
/// and the client it registered stay for the next sign-in.
pub fn signed_out(record: Dynamic) -> Dynamic {
  mcp_oauth.signed_out(record)
}

fn login(home: String, name: String) -> Result(oauth.Login, String) {
  use plan <- result.map(
    network_context.routed(network.Mcp, fn() { mcp_oauth.discover(home, name) }),
  )
  oauth.Login(
    "mcp:" <> name,
    "sign in to " <> name,
    "mcp server",
    oauth.Service,
    "mcp:" <> name,
    oauth.Callback("127.0.0.1", callback_port, "/callback", False),
    fn(grant) { mcp_oauth.authorize(plan, grant) },
    fn(grant, code, _progress) {
      mcp_oauth.exchange(plan, grant, code, grant.issuer)
    },
    fn(credential) { mcp_oauth.account(name, credential) },
    None,
  )
}
