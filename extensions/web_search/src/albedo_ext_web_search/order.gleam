//// The user's provider order, kept in the `web-search` section of
//// extensions.json as `order` (names, first tried first) and `off` (names
//// never tried). A provider the order leaves out follows the named ones, in
//// registry order.

import albedo_sdk/settings
import albedo_sdk/web_search
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

pub type Preference {
  Preference(order: List(String), off: List(String))
}

/// One provider in the user's order, and whether it is tried.
pub type Ranked {
  Ranked(provider: web_search.Provider, on: Bool)
}

pub type Refusal {
  Unknown
  Unsaved(reason: String)
}

pub type Change {
  Up
  Down
  Toggle
}

fn section() -> settings.Section(Preference) {
  settings.section(
    "web-search",
    "Web search provider order",
    settings.WebSearch,
    [],
    {
      use order <- decode.optional_field(
        "order",
        [],
        decode.list(decode.string),
      )
      use off <- decode.optional_field("off", [], decode.list(decode.string))
      decode.success(Preference(order, off))
    },
    Ok,
  )
}

pub fn load() -> Result(Preference, String) {
  settings.load_section(section())
}

pub fn ranked(
  providers: List(web_search.Provider),
  preference: Preference,
) -> List(Ranked) {
  let named =
    preference.order
    |> list.unique
    |> list.filter_map(fn(name) {
      list.find(providers, fn(provider) { provider.name == name })
    })
  let rest =
    list.filter(providers, fn(provider) {
      !list.contains(preference.order, provider.name)
    })
  list.append(named, rest)
  |> list.map(fn(provider) {
    Ranked(provider, !list.contains(preference.off, provider.name))
  })
}

/// The providers in the order a search tries them.
pub fn tried(ranked: List(Ranked)) -> List(web_search.Provider) {
  ranked
  |> list.filter(fn(entry) { entry.on })
  |> list.map(fn(entry) { entry.provider })
}

/// Apply one change against the saved preference under the settings lock.
pub fn apply(
  providers: List(web_search.Provider),
  name: String,
  change: Change,
) -> Result(List(Ranked), Refusal) {
  use _ <- result.try(
    list.find(providers, fn(provider) { provider.name == name })
    |> result.replace_error(Unknown),
  )
  settings.update(section(), encode, fn(prior) {
    Ok(changed(prior, providers, name, change))
  })
  |> result.map(ranked(providers, _))
  |> result.map_error(Unsaved)
}

/// The preference after `change` to the provider `name`, among the
/// `providers` installed now. A provider not installed keeps its place in the
/// saved order and its saved off switch.
pub fn changed(
  prior: Preference,
  providers: List(web_search.Provider),
  name: String,
  change: Change,
) -> Preference {
  let current = ranked(providers, prior)
  let index =
    current
    |> list.take_while(fn(entry) { entry.provider.name != name })
    |> list.length
  let next = case change {
    Up -> swap(current, index - 1)
    Down -> swap(current, index)
    Toggle ->
      list.map(current, fn(entry) {
        case entry.provider.name == name {
          True -> Ranked(..entry, on: !entry.on)
          False -> entry
        }
      })
  }
  preference_for(prior, next)
}

/// `ranked` with the entries at `index` and `index + 1` traded places; the
/// same list when either is out of range.
fn swap(ranked: List(Ranked), index: Int) -> List(Ranked) {
  case index < 0, list.split(ranked, index) {
    False, #(before, [first, second, ..after]) ->
      list.flatten([before, [second, first], after])
    _, _ -> ranked
  }
}

fn preference_for(prior: Preference, ranked: List(Ranked)) -> Preference {
  let names = list.map(ranked, fn(entry) { entry.provider.name })
  let order = replace_visible(prior.order, names, names)
  let hidden_off =
    list.filter(prior.off, fn(name) { !list.contains(names, name) })
  let selected_off =
    ranked
    |> list.filter(fn(entry) { !entry.on })
    |> list.map(fn(entry) { entry.provider.name })
  Preference(order, list.append(hidden_off, selected_off))
}

fn encode(preference: Preference) -> List(settings.Edit) {
  [
    settings.Set("order", json.array(preference.order, json.string)),
    settings.Set("off", json.array(preference.off, json.string)),
  ]
}

// Replace visible slots in the saved order. Hidden providers keep their
// positions.
fn replace_visible(
  prior: List(String),
  remaining: List(String),
  visible: List(String),
) -> List(String) {
  case prior {
    [] -> remaining
    [name, ..rest] ->
      case list.contains(visible, name) {
        False -> [name, ..replace_visible(rest, remaining, visible)]
        True ->
          case remaining {
            [next, ..tail] -> [next, ..replace_visible(rest, tail, visible)]
            [] -> replace_visible(rest, [], visible)
          }
      }
  }
}
