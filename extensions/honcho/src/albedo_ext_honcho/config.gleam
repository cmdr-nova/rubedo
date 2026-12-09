//// The destination is the durable identity of an enrollment. Keys stay in
//// the credential store and are read only when a request is sent.

import albedo_ext_honcho/oauth
import albedo_sdk/network
import albedo_sdk/network_context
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

pub opaque type Config {
  Config(destination: Destination, allow_discord_owner_memory: Bool)
}

fn section() -> settings.Section(Config) {
  let endpoint =
    settings.text(
      "endpoint",
      "endpoint",
      "Honcho server base URL.",
      "https://api.honcho.dev",
    )
  let workspace =
    settings.optional_text("workspace", "workspace", "Honcho workspace ID.")
  let human =
    settings.optional_text(
      "humanPeer",
      "human peer",
      "Peer whose messages build the representation.",
    )
  let assistant =
    settings.text(
      "assistantPeer",
      "assistant peer",
      "Peer that authors Albedo replies.",
      "albedo",
    )
  let allow_discord_owner_memory =
    settings.toggle(
      "allowDiscordOwnerMemory",
      "owner memory on Discord",
      "Discord readers may receive private operator memories. Enables owner recall and transcript export for all Honcho-enabled attached sessions. Run /honcho bind after attachment. After re-enabling, a turn or /honcho retry can resume pending export.",
      False,
    )
  let decoder = {
    use endpoint <- settings.value(endpoint)
    use workspace <- settings.value(workspace)
    use human <- settings.value(human)
    use assistant <- settings.value(assistant)
    use allow_discord_owner_memory <- settings.value(allow_discord_owner_memory)
    decode.success(Config(
      Destination(
        string.remove_suffix(string.trim(endpoint), "/"),
        option.unwrap(workspace, ""),
        option.unwrap(human, ""),
        assistant,
        Operator,
      ),
      allow_discord_owner_memory,
    ))
  }
  settings.section(
    "honcho",
    "Honcho",
    settings.Context,
    [
      settings.field(endpoint),
      settings.field(workspace),
      settings.field(human),
      settings.field(assistant),
      settings.field(allow_discord_owner_memory),
    ],
    decoder,
    fn(config) {
      use destination <- result.map(validate(config.destination))
      Config(..config, destination:)
    },
  )
}

pub fn declaration() -> settings.Declaration {
  settings.declaration(section())
}

/// Discord derives both peers from the authorized conversation.
pub fn discord() -> Result(Destination, String) {
  use config <- result.try(settings.load_section(section()))
  let dest = config.destination
  case dest.workspace {
    "" -> Error("Set honcho.workspace to enroll Discord")
    _ -> Ok(dest)
  }
}

/// The configured endpoint, or the hosted one when the section cannot be
/// read. Sign-in starts from this before a destination is configured.
pub fn endpoint() -> String {
  case settings.load_section(section()) {
    Ok(config) -> config.destination.endpoint
    Error(_) -> "https://api.honcho.dev"
  }
}

pub fn owner_memory_allowed(config: Config, discord_attached: Bool) -> Bool {
  !discord_attached || config.allow_discord_owner_memory
}

pub fn owner_config() -> Result(Config, String) {
  use config <- result.try(settings.load_section(section()))
  use _ <- result.try(validate_owner(config))
  Ok(config)
}

pub fn load() -> Result(Destination, String) {
  settings.load_section(section()) |> result.try(validate_owner)
}

pub fn owner_destination(config: Config) -> Destination {
  config.destination
}

fn validate_owner(config: Config) -> Result(Destination, String) {
  let dest = config.destination
  case dest.workspace, dest.human {
    "", _ | _, "" ->
      Error("Set honcho.workspace and honcho.humanPeer to enroll a session")
    _, _ -> Ok(dest)
  }
}

fn reserved_peer(id: String) -> Bool {
  case id {
    "discord-human-" <> suffix | "discord-assistant-" <> suffix ->
      string.code_unit_size(suffix) == 64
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
  let size = string.code_unit_size(value)
  size > 0 && size <= 512 && valid_bytes(<<value:utf8>>)
}

fn valid_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> -> is_id_byte(byte) && valid_bytes(rest)
    _ -> False
  }
}

fn is_id_byte(byte: Int) -> Bool {
  is_ascii_alnum(byte) || byte == 95 || byte == 45
}

fn is_ascii_alnum(byte: Int) -> Bool {
  byte >= 65
  && byte <= 90
  || byte >= 97
  && byte <= 122
  || byte >= 48
  && byte <= 57
}

/// A multi-request operation can outlive a configuration change. Check the
/// destination after loading the credential so a queued request for the old
/// account cannot take the new account's credential. Canonical `accounts.honcho`
/// accounts are used first; otherwise the legacy `honcho` section of `creds.json`.
/// A stored OAuth grant refreshes its access token under the settings lock; a
/// static `apiKey` is used as saved.
pub fn api_key(dest: Destination) -> Result(String, String) {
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
  use key <- result.try(
    network_context.routed(network.Extension("honcho"), fn() {
      oauth.resolve(home, dest.endpoint)
    }),
  )
  case key != "" && profiles.valid_api_key(key) {
    True -> Ok(key)
    False -> Error(oauth.missing_message)
  }
}
