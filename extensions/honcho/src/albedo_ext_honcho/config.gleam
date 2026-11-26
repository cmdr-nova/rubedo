//// The destination is the durable identity of an enrollment. Keys stay in
//// the credential store and are read only when a request is sent.

import albedo_ext_honcho/oauth
import albedo_sdk/credentials
import albedo_sdk/profiles
import albedo_sdk/settings
import gleam/bool
import gleam/dynamic/decode
import gleam/option
import gleam/result
import gleam/string

pub type Audience {
  Operator
  Discord
}

pub type Destination {
  Destination(
    endpoint: String,
    workspace: String,
    human: String,
    assistant: String,
    audience: Audience,
  )
}

fn section() -> settings.Section(Destination) {
  let endpoint =
    settings.text(
      "endpoint",
      "Endpoint",
      "Honcho server base URL.",
      "https://api.honcho.dev",
    )
  let workspace =
    settings.optional_text("workspace", "Workspace", "Honcho workspace ID.")
  let human =
    settings.optional_text(
      "humanPeer",
      "Human peer",
      "Peer whose messages build the representation.",
    )
  let assistant =
    settings.text(
      "assistantPeer",
      "Assistant peer",
      "Peer that authors Albedo replies.",
      "albedo",
    )
  let decoder = {
    use endpoint <- settings.value(endpoint)
    use workspace <- settings.value(workspace)
    use human <- settings.value(human)
    use assistant <- settings.value(assistant)
    decode.success(Destination(
      string.remove_suffix(string.trim(endpoint), "/"),
      option.unwrap(workspace, ""),
      option.unwrap(human, ""),
      assistant,
      Operator,
    ))
  }
  settings.section(
    "honcho",
    "Honcho memory",
    settings.Context,
    [
      settings.field(endpoint),
      settings.field(workspace),
      settings.field(human),
      settings.field(assistant),
    ],
    decoder,
    validate,
  )
}

pub fn declaration() -> settings.Declaration {
  settings.declaration(section())
}

/// Discord derives both peers from the authorized conversation.
pub fn discord() -> Result(Destination, String) {
  use dest <- result.try(settings.load_section(section()))
  case dest.workspace {
    "" -> Error("Set honcho.workspace to enroll Discord")
    _ -> Ok(dest)
  }
}

/// The configured endpoint, or the hosted one when the section cannot be
/// read. Sign-in starts from this before a destination is configured.
pub fn endpoint() -> String {
  case settings.load_section(section()) {
    Ok(dest) -> dest.endpoint
    Error(_) -> "https://api.honcho.dev"
  }
}

pub fn load() -> Result(Destination, String) {
  use dest <- result.try(settings.load_section(section()))
  case dest.workspace, dest.human {
    "", _ | _, "" ->
      Error("Set honcho.workspace and honcho.humanPeer to enroll a session")
    _, _ -> Ok(dest)
  }
}

fn reserved_peer(id: String) -> Bool {
  case id {
    "discord-human-" <> suffix | "discord-assistant-" <> suffix ->
      string.byte_size(suffix) == 64
    _ -> False
  }
}

fn validate(dest: Destination) -> Result(Destination, String) {
  use <- bool.guard(
    reserved_peer(dest.human) || reserved_peer(dest.assistant),
    Error("Use operator peer IDs outside the Discord memory namespace"),
  )
  case
    profiles.valid_key_endpoint(dest.endpoint),
    dest.workspace == "" || valid_id(dest.workspace),
    dest.human == "" || valid_id(dest.human),
    valid_id(dest.assistant),
    dest.human != dest.assistant
  {
    False, _, _, _, _ -> Error("Invalid Honcho endpoint")
    _, False, _, _, _ | _, _, False, _, _ | _, _, _, False, _ ->
      Error(
        "Honcho IDs allow 1 to 512 ASCII letters, digits, underscores and hyphens",
      )
    _, _, _, _, False -> Error("Use distinct human and assistant Honcho peers")
    _, _, _, _, _ -> Ok(dest)
  }
}

pub fn valid_id(value: String) -> Bool {
  let size = string.byte_size(value)
  size > 0 && size <= 512 && valid_bytes(<<value:utf8>>)
}

fn valid_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<c, rest:bytes>>
      if c >= 65
      && c <= 90
      || c >= 97
      && c <= 122
      || c >= 48
      && c <= 57
      || c == 95
      || c == 45
    -> valid_bytes(rest)
    _ -> False
  }
}

/// A multi-request operation can outlive a configuration change. Check the
/// destination after loading the credential so a queued request for the old
/// account cannot take the new account's credential. A signed-in account is
/// used first; otherwise the saved `honcho` section of creds.json. A stored
/// OAuth grant refreshes its access token here; a static `apiKey` is used as
/// saved.
pub fn api_key(dest: Destination) -> Result(String, String) {
  let missing =
    "Sign in to Honcho or set honcho.apiKey in creds.json to a valid bearer key"
  use current <- result.try(discord())
  let valid = case dest.audience {
    Operator -> current == dest
    Discord ->
      current.endpoint == dest.endpoint && current.workspace == dest.workspace
  }
  use _ <- result.try(case valid {
    True -> Ok(Nil)
    False -> Error("Honcho destination changed")
  })
  let home = settings.home()
  let key = case credentials.accounts(home, "honcho", oauth.decoder()) {
    Ok([account, ..]) -> oauth.account_access(account, dest.endpoint)
    _ ->
      case credentials.service(home, "honcho", oauth.decoder()) {
        Ok(stored) -> oauth.access(home, dest.endpoint, stored)
        Error(_) -> Error(missing)
      }
  }
  use key <- result.try(key)
  case key != "" && profiles.valid_api_key(key) {
    True -> Ok(key)
    False -> Error(missing)
  }
}
