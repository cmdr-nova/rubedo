import albedo_sdk/input
import albedo_sdk/settings
import gleam/dynamic/decode
import gleam/result

pub const default_debounce = 1500

fn debounce() -> settings.Setting(Int) {
  settings.whole(
    "debounceMs",
    "message debounce (ms)",
    "Wait for follow-up messages before starting a turn. Set to 0 to skip debounce, channel jitter, and typing holds.",
    default_debounce,
    0,
    input.event_hold_max_ms,
  )
}

pub fn section() -> settings.Section(Int) {
  settings.section(
    "discord",
    "Discord",
    settings.Tools,
    [settings.field(debounce())],
    settings.value(debounce(), decode.success),
    Ok,
  )
}

pub fn debounce_ms() -> Int {
  settings.load_section(section()) |> result.unwrap(default_debounce)
}
