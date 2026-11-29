//// Local administration and authenticated companion callbacks for hosted use.

import albedo/lifecycle/iroh.{type Message}
import albedo/lifecycle/pairing
import albedo/refusal
import albedo/storage/iroh_grants
import albedo_sdk/http_api
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{type Method, Delete, Get, Patch, Post, Put}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist.{type ResponseData}

pub const signer_header = "x-albedo-iroh-signer"

fn bearer(req: Request(body)) -> String {
  case request.get_header(req, "authorization") {
    Ok("Bearer " <> token) -> token
    _ -> ""
  }
}

pub opaque type Operation {
  Invite
  ListBrowsers
  RenameBrowser(id: String)
  RevokeBrowser(id: String)
  BrowserConnected(id: String)
  Disable
  Configure
  CompanionReady
  Redeem
  CheckBrowser(id: String)
  Unknown
}

pub fn operation(method: Method, path: List(String)) -> Operation {
  case method, path {
    Post, ["server", "iroh", "invitations"] -> Invite
    Get, ["server", "iroh", "browsers"] -> ListBrowsers
    Patch, ["server", "iroh", "browsers", id] -> RenameBrowser(id)
    Post, ["server", "iroh", "browsers", id, "connected"] ->
      BrowserConnected(id)
    Delete, ["server", "iroh", "browsers", id] -> RevokeBrowser(id)
    Delete, ["server", "iroh"] -> Disable
    Patch, ["server", "iroh"] -> Configure
    Post, ["server", "iroh", "ready"] -> CompanionReady
    Post, ["server", "iroh", "redeem"] -> Redeem
    Get, ["server", "iroh", "browsers", id] -> CheckBrowser(id)
    _, _ -> Unknown
  }
}

pub fn forbidden() -> Response(ResponseData) {
  ingress_failure(refusal.IrohBrowserForbidden)
}

pub fn preauthorize(
  operation: Operation,
  owner: Subject(Message),
  req: Request(body),
  daemon_bearer: Bool,
) -> Result(Bool, Response(ResponseData)) {
  case operation {
    CompanionReady | Redeem | CheckBrowser(_) | BrowserConnected(_) ->
      iroh.call(owner, iroh.Authenticate(bearer(req), _))
      |> result.replace(True)
      |> result.map_error(ingress_failure)
    Invite
    | ListBrowsers
    | RenameBrowser(_)
    | RevokeBrowser(_)
    | Disable
    | Configure
    | Unknown -> Ok(daemon_bearer)
  }
}

pub fn forwarded(
  owner: Subject(Message),
  req: Request(body),
  path: List(String),
  signer: String,
) -> Result(Nil, Response(ResponseData)) {
  let upgrade =
    request.get_header(req, "upgrade")
    |> result.map(string.lowercase)
  use <- bool.guard(
    !endpoint_id(signer)
      || !browser_route(req.method, path, upgrade == Ok("websocket")),
    Error(forbidden()),
  )
  iroh.call(owner, iroh.Authorize(bearer(req), signer, _))
  |> result.map_error(ingress_failure)
}

/// Whether a paired app may make this request: the exact method, the path
/// segments, and whether it is a WebSocket upgrade. Each allowed shape is
/// listed; `_` stands for one segment of any value. Pairing management under
/// `/server/iroh` is never allowed.
pub fn browser_route(
  method: Method,
  path: List(String),
  websocket: Bool,
) -> Bool {
  case method, path, websocket {
    Get, ["events"], True
    | Get, ["terminals", _], True
    | Get, ["auth"], False
    | Post, ["extensions", "agents", "sessions", _, _], False
    | Get, ["extensions", "artifacts", "items"], False
    | Get, ["extensions", "artifacts", "items", _], False
    | Delete, ["extensions", "artifacts", "items", _], False
    | Get, ["extensions", "honcho", "sessions", _], False
    | Post, ["extensions", "honcho", "sessions", _], False
    | Get, ["extensions", "links", "groups"], False
    | Post, ["extensions", "links", "groups"], False
    | Delete, ["extensions", "links", "groups"], False
    | Get, ["extensions", "mail", "sessions", _, "queue"], False
    | Delete, ["extensions", "mail", "sessions", _, "queue"], False
    | Put, ["extensions", "mail", "sessions", _, "queue", "order"], False
    | Delete, ["extensions", "mail", "sessions", _, "queue", _], False
    | Post, ["extensions", "mail", "sessions", _, "queue", _, "first"], False
    | Get, ["extensions", "paperclips", "items"], False
    | Post, ["extensions", "paperclips", "items"], False
    | Get, ["extensions", "paperclips", "items", _], False
    | Patch, ["extensions", "paperclips", "items", _], False
    | Delete, ["extensions", "paperclips", "items", _], False
    | Get, ["extensions", "photon", "status"], False
    | Get, ["extensions", "run", "sessions", _, "jobs"], False
    | Get, ["extensions", "run", "sessions", _, "jobs", "recent"], False
    | Get, ["extensions", "run", "sessions", _, "jobs", _, "output"], False
    | Post, ["extensions", "run", "sessions", _, "jobs", _, "stop"], False
    | Get, ["extensions", "schedule", "jobs"], False
    | Post, ["extensions", "schedule", "jobs"], False
    | Get, ["extensions", "schedule", "jobs", _], False
    | Patch, ["extensions", "schedule", "jobs", _], False
    | Delete, ["extensions", "schedule", "jobs", _], False
    | Get, ["extensions", "skills", "loads"], False
    | Get, ["extensions", "web-search", "providers"], False
    | Get, ["extensions", "work", "items"], False
    | Post, ["extensions", "work", "items"], False
    | Get, ["extensions", "work", "items", _], False
    | Patch, ["extensions", "work", "items", _], False
    | Delete, ["extensions", "work", "items", _], False
    | Get, ["hosts"], False
    | Get, ["models"], False
    | Get, ["server"], False
    | Get, ["sessions"], False
    | Get, ["sessions", _], False
    | Put, ["sessions", _], False
    | Delete, ["sessions", _], False
    | Get, ["sessions", _, "active-output", _], False
    | Get, ["sessions", _, "catalog"], False
    | Get, ["sessions", _, "changes"], False
    | Put, ["sessions", _, "compactions", _], False
    | Get, ["sessions", _, "compactions", _], False
    | Get, ["sessions", _, "configuration"], False
    | Patch, ["sessions", _, "configuration"], False
    | Get, ["sessions", _, "context"], False
    | Get, ["sessions", _, "context-window"], False
    | Get, ["sessions", _, "context", _, "sections", _], False
    | Get, ["sessions", _, "events"], False
    | Get, ["sessions", _, "fast-mode"], False
    | Patch, ["sessions", _, "fast-mode"], False
    | Get, ["sessions", _, "files"], False
    | Get, ["sessions", _, "history"], False
    | Get, ["sessions", _, "history", "content"], False
    | Get, ["sessions", _, "history", _], False
    | Get, ["sessions", _, "history", _, _], False
    | Put, ["sessions", _, "inputs", _], False
    | Get, ["sessions", _, "inputs", _], False
    | Post, ["sessions", _, "inputs", _, "cancel"], False
    | Post, ["sessions", _, "inputs", _, "edit"], False
    | Post, ["sessions", _, "inputs", _, "hold"], False
    | Delete, ["sessions", _, "inputs", _, "hold"], False
    | Post, ["sessions", _, "interrupt"], False
    | Post, ["sessions", _, "kernel", "restart"], False
    | Post, ["sessions", _, "kernel", "upgrade"], False
    | Get, ["sessions", _, "media"], False
    | Post, ["sessions", _, "media", "shake"], False
    | Post, ["sessions", _, "reload"], False
    | Get, ["sessions", _, "requests"], False
    | Post, ["sessions", _, "rewind"], False
    | Put, ["sessions", _, "shell-commands", _], False
    | Get, ["sessions", _, "shell-commands", _], False
    | Get, ["sessions", _, "shell-commands", _, "output"], False
    | Post, ["sessions", _, "shell-commands", _, "stop"], False
    | Put, ["sessions", _, "side-questions", _], False
    | Patch, ["sessions", _, "side-questions", _], False
    | Post, ["sessions", _, "side-questions", _, "cancel"], False
    | Get, ["sessions", _, "status"], False
    | Post, ["sessions", _, "title-generation"], False
    | Put, ["sessions", _, "uploads", _], False
    | Put, ["sessions", _, "visits", _], False
    | Post, ["sessions", _, "workspace"], False
    | Get, ["settings"], False
    | Get, ["settings", "capabilities"], False
    | Get, ["settings", "extension_settings"], False
    | Get, ["settings", "extensions"], False
    | Get, ["settings", "mcp"], False
    | Get, ["settings", "models"], False
    | Get, ["settings", "providers"], False
    | Get, ["settings", "ui"], False
    | Get, ["storage"], False
    | Delete, ["terminals", _], False
    | Get, ["usage"], False
    | Get, ["workspaces"], False
    -> True
    _, _, _ -> False
  }
}

pub fn handle(
  operation: Operation,
  owner: Subject(Message),
  req: Request(BitArray),
) -> Response(ResponseData) {
  let outcome = case operation {
    Invite -> {
      use name <- result.try(
        http_api.body(req, ["name"], {
          use name <- decode.optional_field(
            "name",
            None,
            decode.map(browser_name_decoder(), Some),
          )
          decode.success(name)
        }),
      )
      use invite <- result.try(
        iroh.invite(owner, name) |> result.map_error(refusal.failure),
      )
      Ok(http_api.reply(
        201,
        json.object(
          list.flatten([
            case invite.name {
              "" -> []
              name -> [#("name", json.string(name))]
            },
            [
              #("code", json.string(invite.code)),
              #("expires_at", json.int(invite.expires_at)),
              #("endpoint_id", json.string(invite.endpoint.id)),
              #("relay", json.string(invite.endpoint.relay)),
              #("web_url", json.string(invite.web_url)),
            ],
          ]),
        ),
      ))
    }
    ListBrowsers -> {
      use _ <- result.try(http_api.empty_body(req))
      use listing <- result.try(call(owner, iroh.ListBrowsers))
      Ok(
        http_api.reply(
          200,
          json.object([
            #("enabled", json.bool(listing.enabled)),
            #(
              "browsers",
              json.array(listing.browsers, iroh_grants.browser_json),
            ),
            ..addresses_json(listing.addresses)
          ]),
        )
        |> response.set_header("etag", pairing.addresses_tag(listing.addresses)),
      )
    }
    Configure -> {
      use #(web_url, relay) <- result.try(
        http_api.body(req, ["web_url", "relay"], {
          use web_url <- decode.optional_field(
            "web_url",
            pairing.Keep,
            change(),
          )
          use relay <- decode.optional_field("relay", pairing.Keep, change())
          decode.success(#(web_url, relay))
        }),
      )
      use web_url <- result.try(checked(
        web_url,
        pairing.web_address,
        "The web address must use HTTPS, or HTTP on this computer such as http://localhost:8080.",
      ))
      use relay <- result.try(checked(
        relay,
        pairing.relay_origin,
        "The relay must be an HTTPS origin such as https://relay.example.org, with nothing after the host and port.",
      ))
      use observed <- result.try(
        request.get_header(req, "if-match")
        |> result.replace_error(http_api.Failure(
          428,
          "precondition_required",
          "If-Match is required. Read the pairing addresses and send their ETag with the change.",
        )),
      )
      use addresses <- result.try(
        call(owner, iroh.Configure(observed, web_url, relay, _)),
      )
      Ok(
        http_api.reply(200, json.object(addresses_json(addresses)))
        |> response.set_header("etag", pairing.addresses_tag(addresses)),
      )
    }
    RenameBrowser(id) -> {
      use _ <- result.try(validate_id(id))
      use name <- result.try(
        http_api.body(req, ["name"], {
          use name <- decode.field("name", browser_name_decoder())
          decode.success(name)
        }),
      )
      use found <- result.try(call(owner, iroh.Rename(id, name, _)))
      case found {
        True -> Ok(no_content())
        False ->
          Error(http_api.Failure(
            404,
            "iroh_browser_not_found",
            "No paired app has that ID. Run albedo pair list to see the IDs.",
          ))
      }
    }
    BrowserConnected(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Connected(bearer(req), id, _)))
      Ok(no_content())
    }
    RevokeBrowser(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Revoke(id, _)))
      Ok(no_content())
    }
    Disable -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(call(owner, iroh.Disable))
      Ok(no_content())
    }
    CompanionReady -> {
      use endpoint <- result.try(http_api.body(
        req,
        ["endpoint_id", "relay"],
        endpoint_decoder(),
      ))
      use _ <- result.try(validate_id(endpoint.id))
      use _ <- result.try(call(owner, iroh.Ready(bearer(req), endpoint, _)))
      Ok(no_content())
    }
    Redeem -> {
      use #(code, signer, name) <- result.try(http_api.body(
        req,
        ["code", "signer_id", "name"],
        redeem_decoder(),
      ))
      use _ <- result.try(validate_id(signer))
      use _ <- result.try(
        call(owner, iroh.Redeem(bearer(req), code, signer, name, _)),
      )
      Ok(no_content())
    }
    CheckBrowser(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Authorize(bearer(req), id, _)))
      Ok(no_content())
    }
    Unknown ->
      Error(http_api.Failure(404, "not_found", "pairing route not found"))
  }
  case outcome {
    Ok(reply) -> reply
    Error(reason) -> http_api.fail(reason)
  }
}

fn call(
  owner: Subject(Message),
  message: fn(Subject(Result(value, refusal.Refusal))) -> Message,
) -> Result(value, http_api.Failure) {
  iroh.call(owner, message) |> result.map_error(refusal.failure)
}

fn no_content() -> Response(ResponseData) {
  response.new(204)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn ingress_failure(reason: refusal.Refusal) -> Response(ResponseData) {
  let reply =
    http_api.fail(refusal.failure(reason))
    |> response.set_header("connection", "close")
  case reason {
    refusal.IrohAuthenticationRequired ->
      response.set_header(reply, "www-authenticate", "Bearer")
    _ -> reply
  }
}

fn endpoint_id(value: String) -> Bool {
  string.byte_size(value) == 64
  && string.lowercase(value) == value
  && result.is_ok(bit_array.base16_decode(value))
}

fn validate_id(id: String) -> Result(Nil, http_api.Failure) {
  case endpoint_id(id) {
    True -> Ok(Nil)
    False ->
      Error(http_api.Failure(
        400,
        "invalid_request",
        "invalid browser ID; use the full ID from albedo pair list",
      ))
  }
}

fn addresses_json(addresses: pairing.Addresses) -> List(#(String, json.Json)) {
  [
    #("web_url", json.string(addresses.web_url)),
    #("relay", json.string(addresses.relay)),
  ]
}

/// JSON null returns an address to its default.
fn change() -> decode.Decoder(pairing.Change) {
  decode.optional(http_api.bounded_string(512, True))
  |> decode.map(fn(value) {
    case value {
      Some(value) -> pairing.Set(string.trim(value))
      None -> pairing.Reset
    }
  })
}

fn checked(
  change: pairing.Change,
  check: fn(String) -> Result(String, Nil),
  problem: String,
) -> Result(pairing.Change, http_api.Failure) {
  case change {
    pairing.Set(value) ->
      check(value)
      |> result.map(pairing.Set)
      |> result.replace_error(http_api.invalid(problem))
    pairing.Keep | pairing.Reset -> Ok(change)
  }
}

fn endpoint_decoder() -> decode.Decoder(pairing.Endpoint) {
  use id <- decode.field("endpoint_id", http_api.bounded_string(64, True))
  use relay <- decode.field("relay", http_api.bounded_string(512, True))
  // The relay goes into invitations, whose reader accepts only an origin.
  case pairing.relay_origin(relay) {
    Ok(_) -> decode.success(pairing.Endpoint(id, relay))
    Error(Nil) ->
      decode.failure(pairing.Endpoint(id, relay), "HTTPS relay origin")
  }
}

/// The name a paired app is shown under: `raw` without surrounding
/// whitespace, accepted when that is 1 to 80 UTF-8 bytes with no C0 control,
/// DEL, or C1 control character. Other characters, such as bidirectional
/// formatting marks, are accepted.
pub fn browser_name(raw: String) -> Result(String, Nil) {
  let name = string.trim(raw)
  case
    name != ""
    && string.byte_size(name) <= 80
    && list.all(string.to_utf_codepoints(name), fn(point) {
      let value = string.utf_codepoint_to_int(point)
      value >= 32 && !{ value >= 127 && value <= 159 }
    })
  {
    True -> Ok(name)
    False -> Error(Nil)
  }
}

fn browser_name_decoder() -> decode.Decoder(String) {
  use raw <- decode.then(decode.string)
  case browser_name(raw) {
    Ok(name) -> decode.success(name)
    Error(Nil) ->
      decode.failure(
        raw,
        "browser name of 1 to 80 UTF-8 bytes without control characters",
      )
  }
}

fn redeem_decoder() -> decode.Decoder(#(String, String, String)) {
  use code <- decode.field("code", http_api.bounded_string(43, True))
  use id <- decode.field("signer_id", http_api.bounded_string(64, True))
  use name <- decode.field("name", browser_name_decoder())
  decode.success(#(code, id, name))
}
