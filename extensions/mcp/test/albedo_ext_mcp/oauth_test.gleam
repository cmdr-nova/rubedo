//// OAuth token selection and credential-store boundaries: only bearer tokens are
//// sent, `signed_in` keeps prior client registration and rejects malformed
//// credential stores instead of panicking, and `access` rejects malformed
//// refresh/client metadata with typed errors.

import albedo_bytes/ids
import albedo_bytes/term
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/oauth_discovery
import albedo_ext_mcp/sign_in
import albedo_file
import albedo_model as types
import albedo_property
import albedo_protect
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import qcheck

fn tokens(token_type: List(Dynamic)) -> dict.Dict(String, Dynamic) {
  let fields = [#("access_token", dynamic.string("token"))]
  case token_type {
    [] -> dict.from_list(fields)
    [kind, ..] -> dict.from_list([#("token_type", kind), ..fields])
  }
}

fn obj(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn non_object_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("bad")), [
    qcheck.return(dynamic.int(42)),
    qcheck.return(dynamic.bool(True)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.string("x")])),
  ])
}

fn non_string_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.int(42)), [
    qcheck.return(dynamic.bool(False)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.string("x")])),
    qcheck.return(obj([#("nested", dynamic.string("v"))])),
  ])
}

fn with_temp_home(name: String, body: fn(String) -> Nil) -> Nil {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let dir =
    albedo_file.join(tmp, "mcp_oauth_" <> name <> "_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(dir)
  albedo_protect.finally(fn() { body(dir) }, fn() {
    let _ = albedo_file.delete_tree(dir)
    Nil
  })
}

fn write_creds(home: String, document: Dynamic) -> Nil {
  write_text(home, "creds.json", types.encode_value(document) |> json.to_string)
}

fn write_extensions(home: String, document: Dynamic) -> Nil {
  write_text(
    home,
    "extensions.json",
    types.encode_value(document) |> json.to_string,
  )
}

fn write_text(home: String, file: String, text: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, file),
      bit_array.from_string(text),
    )
  Nil
}

pub fn discover_refuses_servers_with_oauth_disabled_test() -> Nil {
  use home <- with_temp_home("oauth_disabled")
  write_extensions(
    home,
    obj([
      #(
        "mcp",
        obj([
          #(
            "servers",
            obj([
              #(
                "web",
                obj([
                  #("type", dynamic.string("http")),
                  #("url", dynamic.string("https://mcp.example/mcp")),
                  #("oauth", dynamic.bool(False)),
                ]),
              ),
              #(
                "local",
                obj([
                  #("type", dynamic.string("stdio")),
                  #("command", dynamic.string("mcp-server")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ]),
  )
  assert oauth.discover(home, "web")
    == Error("OAuth sign-in is disabled for this server")
  assert oauth.discover(home, "local") == Error("only HTTP MCP servers sign in")
}

pub fn stale_challenge_does_not_replace_changed_server_sign_in_test() -> Nil {
  use home <- with_temp_home("stale_challenge")
  write_text(
    home,
    "creds.json",
    "{\"mcp\":{\"docs\":{\"oauth\":{\"resource\":\"https://old.example/mcp\",\"state\":\"signed_in\",\"access\":\"old-token\"}}}}",
  )
  write_text(
    home,
    "extensions.json",
    "{\"mcp\":{\"servers\":{\"docs\":{\"type\":\"http\",\"url\":\"https://new.example/mcp\"}}}}",
  )

  let client.Auth(token: _, challenged:) =
    oauth.auth(home, "docs", "https://old.example/mcp")
  assert challenged(401, "Bearer")
    == "MCP server configuration changed; reload before updating its sign-in"
  assert oauth.access(home, "docs", "https://old.example/mcp", None)
    == Ok(Some("old-token"))
}

pub fn candidate_challenge_records_sign_in_before_server_is_saved_test() -> Nil {
  use home <- with_temp_home("candidate_challenge")
  let client.Auth(token: _, challenged:) =
    oauth.candidate_auth(home, "web", "https://new.example/mcp")
  assert challenged(401, "Bearer") == "the server asks you to sign in"
  assert oauth.access(home, "web", "https://new.example/mcp", None)
    == Error("the server asks you to sign in")
}

/// The 2025-03-26 default endpoints are used over https, and over plain http
/// only at a loopback address.
pub fn default_endpoints_need_https_or_loopback_test() -> Nil {
  list.each(
    [
      "https://mcp.example/mcp", "http://127.0.0.1:8080/mcp",
      "http://127.9.0.1/mcp", "http://localhost:1/mcp", "http://LOCALHOST/mcp",
      "http://[::1]:8080/mcp",
    ],
    fn(url) {
      assert oauth_discovery.default_endpoints_allowed(url)
    },
  )
  list.each(
    [
      "http://mcp.example/mcp", "http://10.0.0.1/mcp", "http://0.0.0.0/mcp",
      "http://127.example.com/mcp", "http://127.0.0.256/mcp", "http://[::2]/mcp",
      "ftp://127.0.0.1/mcp", "not a url",
    ],
    fn(url) {
      assert !oauth_discovery.default_endpoints_allowed(url)
    },
  )
}

pub fn only_bearer_tokens_are_sent_test() -> Nil {
  assert oauth.sendable(tokens([]))
  list.each(["bearer", "Bearer", "BEARER"], fn(kind) {
    assert oauth.sendable(tokens([dynamic.string(kind)]))
  })
  list.each(
    [
      dynamic.string("mac"),
      dynamic.string("DPoP"),
      dynamic.string(""),
      dynamic.int(42),
      dynamic.nil(),
      dynamic.list([dynamic.string("bearer")]),
    ],
    fn(kind) {
      assert !oauth.sendable(tokens([kind]))
    },
  )
}

pub fn signed_in_and_keep_preserve_registration_and_reject_malformed_stores_test() -> Nil {
  let registration = obj([#("client_id", dynamic.string("cid-1"))])
  let prior_oauth =
    obj([
      #("registration", registration),
      #("challengeScope", dynamic.string("read write")),
      #("access", dynamic.string("old-token")),
    ])
  let creds =
    obj([
      #("other", dynamic.string("kept")),
      #(
        "mcp",
        obj([
          #(
            "docs",
            obj([
              #("bearerToken", dynamic.string("static")),
              #("oauth", prior_oauth),
            ]),
          ),
          #("other_server", obj([#("bearerToken", dynamic.string("x"))])),
        ]),
      ),
    ])
  let credential =
    obj([
      #("access", dynamic.string("new-token")),
      #("state", dynamic.string("signed_in")),
    ])
  let assert Ok(updated) = oauth.signed_in(creds, "docs", credential)
  let assert Ok(kept_reg) =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "registration"], decode.dynamic),
    )
  assert kept_reg == registration
  let assert Ok("read write") =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "challengeScope"], decode.string),
    )
  let assert Ok("new-token") =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "access"], decode.string),
    )
  let assert Ok("kept") =
    decode.run(updated, decode.at(["other"], decode.string))
  let assert Ok("x") =
    decode.run(
      updated,
      decode.at(["mcp", "other_server", "bearerToken"], decode.string),
    )
  assert sign_in.keep(creds, "mcp:docs", credential) == Ok(updated)
  assert sign_in.keep(creds, "other:provider", credential) == Ok(creds)

  use bad <- albedo_property.run(20, non_object_generator())
  assert oauth.signed_in(bad, "docs", credential)
    == Error("invalid MCP credential store")
  assert oauth.signed_in(obj([#("mcp", bad)]), "docs", credential)
    == Error("invalid MCP credential store")
  assert oauth.signed_in(
      obj([#("mcp", obj([#("docs", bad)]))]),
      "docs",
      credential,
    )
    == Error("invalid MCP credential store")
  assert oauth.signed_in(creds, "docs", bad)
    == Error("invalid MCP credential store")
  assert sign_in.keep(bad, "mcp:docs", credential)
    == Error("invalid MCP credential store")
}

/// Saved client metadata no refresh can use refuses access whether or not
/// the server refused the token yet: the expired token is never sent, and
/// the answer is the metadata error, not a refresh that could not be asked.
fn assert_metadata_refused(home: String, url: String) -> Nil {
  let unasked = oauth.access(home, "docs", url, None)
  let assert Error(_) = unasked
  assert oauth.access(home, "docs", url, Some("tok")) == unasked
}

pub fn refresh_rejects_malformed_resource_and_client_metadata_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("refresh")
  use bad <- albedo_property.run(20, non_string_generator())

  let bad_resource_creds =
    obj([
      #(
        "mcp",
        obj([
          #(
            "docs",
            obj([
              #(
                "oauth",
                obj([
                  #("resource", dynamic.string(url)),
                  #("state", dynamic.string("signed_in")),
                  #("access", dynamic.string("tok")),
                  #("expires", dynamic.int(0)),
                  #("refresh", dynamic.string("ref")),
                  #("resourceParameter", bad),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ])
  write_creds(home, bad_resource_creds)
  assert oauth.access(home, "docs", url, None)
    == Error("MCP OAuth resourceParameter must be a string")

  let endpoint = #(
    "tokenEndpoint",
    dynamic.string("https://auth.example/token"),
  )
  let client_id = #("clientId", dynamic.string("cid"))
  list.each(
    [
      [#("tokenEndpoint", bad), client_id],
      [endpoint, #("clientId", bad)],
      [client_id],
      [endpoint],
    ],
    fn(metadata) {
      write_creds(home, client_creds(url, metadata))
      assert_metadata_refused(home, url)
    },
  )
}

/// Saved metadata whose endpoint or client ID is a string no token request
/// can use is refused like a missing or mistyped one, rather than sending
/// the expired token when the request cannot be made.
pub fn refresh_rejects_unusable_client_metadata_strings_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("refresh_strings")
  let client_id = #("clientId", dynamic.string("cid"))
  let endpoints = [
    "", "token", "/token", "auth.example/token", "ftp://auth.example/token",
    "https://", "https:///token", "file:///token",
  ]
  list.each(endpoints, fn(endpoint) {
    write_creds(
      home,
      client_creds(url, [
        #("tokenEndpoint", dynamic.string(endpoint)),
        client_id,
      ]),
    )
    assert_metadata_refused(home, url)
  })
  write_creds(
    home,
    client_creds(url, [
      #("tokenEndpoint", dynamic.string("https://auth.example/token")),
      #("clientId", dynamic.string("")),
    ]),
  )
  assert_metadata_refused(home, url)
}

/// A creds document whose `docs` sign-in has expired and holds a refresh
/// token, with `metadata` as its client fields.
fn client_creds(url: String, metadata: List(#(String, Dynamic))) -> Dynamic {
  obj([
    #(
      "mcp",
      obj([
        #(
          "docs",
          obj([
            #(
              "oauth",
              obj([
                #("resource", dynamic.string(url)),
                #("state", dynamic.string("signed_in")),
                #("access", dynamic.string("tok")),
                #("expires", dynamic.int(0)),
                #("refresh", dynamic.string("ref")),
                #("resourceParameter", dynamic.string(url)),
                ..metadata
              ]),
            ),
          ]),
        ),
      ]),
    ),
  ])
}
