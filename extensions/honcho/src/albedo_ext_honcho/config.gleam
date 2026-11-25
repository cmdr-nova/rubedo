//// The destination is the durable identity of an enrollment. Keys stay in
//// the credential store and are read only when a request is sent.

import albedo_sdk/credentials
import albedo_sdk/profiles
import albedo_sdk/settings
import gleam/dynamic/decode
import gleam/option
import gleam/result
import gleam/string

pub type Destination {
  Destination(
    endpoint: String,
    workspace: String,
    human: String,
    assistant: String,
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

pub fn load() -> Result(Destination, String) {
  use dest <- result.try(settings.load_section(section()))
  case dest.workspace, dest.human {
    "", _ | _, "" ->
      Error("Set honcho.workspace and honcho.humanPeer to enroll a session")
    _, _ -> Ok(dest)
  }
}

fn validate(dest: Destination) -> Result(Destination, String) {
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
/// destination after loading the key so a queued request for the old account
/// cannot take the new account's credential.
pub fn api_key(dest: Destination) -> Result(String, String) {
  let missing = "Set honcho.apiKey in creds.json to a valid bearer key"
  use key <- result.try(
    credentials.service(
      settings.home(),
      "honcho",
      decode.at(["apiKey"], decode.string),
    )
    |> result.replace_error(missing),
  )
  use current <- result.try(load())
  case current == dest, key != "" && profiles.valid_api_key(key) {
    False, _ -> Error("Honcho destination changed")
    True, True -> Ok(key)
    True, False -> Error(missing)
  }
}
