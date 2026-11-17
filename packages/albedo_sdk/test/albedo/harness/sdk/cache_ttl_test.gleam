//// The wildcard retry algorithm must agree with exhaustive small-pattern
//// matching, including overlapping wildcard retries. HTTP E2E cannot cover
//// this combinatorial space or reliably catch exponential work regressions.
//// Layer permutations also catch replacement-order and invalid-shadowing bugs
//// without relying on the daemon-wide file cache or background fetch timing.

import albedo/harness/sdk/cache_ttl
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

fn words(alphabet: List(String), length: Int) -> List(String) {
  case length {
    0 -> [""]
    _ -> {
      let shorter = words(alphabet, length - 1)
      list.append(
        [""],
        list.flat_map(alphabet, fn(head) {
          list.map(shorter, fn(tail) { head <> tail })
        }),
      )
    }
  }
}

// An intentionally exhaustive oracle for bounded inputs; the production
// matcher must not explore both branches recursively on long inputs.
fn exhaustive(pattern: List(String), value: List(String)) -> Bool {
  case pattern, value {
    [], [] -> True
    ["*", ..rest], _ ->
      exhaustive(rest, value)
      || case value {
        [_, ..tail] -> exhaustive(pattern, tail)
        [] -> False
      }
    [head, ..rest], [letter, ..tail] -> head == letter && exhaustive(rest, tail)
    _, _ -> False
  }
}

pub fn wildcard_retry_agrees_with_exhaustive_matching_test() -> Nil {
  list.each(words(["a", "b", "*"], 5), fn(pattern) {
    list.each(words(["a", "b"], 4), fn(value) {
      cache_ttl.matches_glob(pattern, value)
      |> should.equal(exhaustive(
        string.to_graphemes(pattern),
        string.to_graphemes(value),
      ))
    })
  })
}

pub fn repeated_wildcards_fail_without_exponential_backtracking_test() -> Nil {
  let pattern = string.repeat("*a", 24) <> "b"
  cache_ttl.matches_glob(pattern, string.repeat("a", 48))
  |> should.be_false
}

pub fn wildcard_matches_unicode_graphemes_and_only_star_is_special_test() -> Nil {
  cache_ttl.matches_glob("É*👩‍💻?", "éclair👩‍💻?") |> should.be_true
  cache_ttl.matches_glob("é*", "éclair") |> should.be_true
  cache_ttl.matches_glob("a?", "ab") |> should.be_false
  cache_ttl.matches_glob("[ab]", "a") |> should.be_false
}

fn entry(id: String, policy: String) -> dict.Dict(String, dynamic.Dynamic) {
  dict.from_list([
    #("id", dynamic.string(id)),
    #("policy", dynamic.string(policy)),
    #("evidence", dynamic.string("measured")),
  ])
}

fn raw_entry(fields: dict.Dict(String, dynamic.Dynamic)) -> dynamic.Dynamic {
  fields
  |> dict.to_list
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}

pub fn three_layers_keep_replacements_in_place_and_new_ids_first_test() -> Nil {
  let defaults = [entry("specific", "fixed"), entry("general", "evict")]
  let remote = [entry("general", "refresh"), entry("gateway", "evict")]
  // Replacement position in the incoming layer must not move the old entry.
  list.each(
    [
      [
        entry("general", "fixed"),
        entry("laptop", "refresh"),
        entry("gateway", "fixed"),
      ],
      [
        entry("gateway", "fixed"),
        entry("general", "fixed"),
        entry("laptop", "refresh"),
      ],
    ],
    fn(local) {
      let table =
        cache_ttl.merge_layers([
          #("default", defaults),
          #("remote", remote),
          #("local", local),
        ])
        |> list.map(raw_entry)
        |> cache_ttl.decode_table([])
      list.map(table.entries, fn(e) { #(e.id, e.layer, e.policy) })
      |> should.equal([
        #("laptop", "local", cache_ttl.Refresh),
        #("gateway", "local", cache_ttl.Fixed),
        #("specific", "default", cache_ttl.Fixed),
        #("general", "local", cache_ttl.Fixed),
      ])
    },
  )
}

pub fn invalid_override_shadows_previous_entry_before_decoding_test() -> Nil {
  let table =
    cache_ttl.merge_layers([
      #("default", [entry("specific", "fixed"), entry("general", "evict")]),
      #("local", [entry("general", "invalid")]),
    ])
    |> list.map(raw_entry)
    |> cache_ttl.decode_table([])
  list.map(table.entries, fn(e) { #(e.id, e.layer, e.policy) })
  |> should.equal([#("specific", "default", cache_ttl.Fixed)])
}

fn clocked(policy: cache_ttl.Policy, tiers: List(Int)) -> cache_ttl.Entry {
  cache_ttl.Entry(
    "fixture",
    "local",
    cache_ttl.Match(None, None, None),
    policy,
    cache_ttl.Response,
    Some(list.map(tiers, cache_ttl.Tier(_, None))),
    None,
    None,
    cache_ttl.Measured,
    "",
    "",
    "",
  )
}

pub fn the_shortest_cache_mark_is_the_lifetime_test() -> Nil {
  cache_ttl.lifetime([3600, 300, 3600], Some(clocked(cache_ttl.Refresh, [60])))
  |> should.equal(Some(300))
}

pub fn without_marks_the_table_clock_is_the_lifetime_test() -> Nil {
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Refresh, [1800, 3600])))
  |> should.equal(Some(1800))
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Fixed, [120])))
  |> should.equal(Some(120))
}

pub fn best_effort_or_unknown_caches_have_no_lifetime_test() -> Nil {
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Evict, [])))
  |> should.equal(None)
  cache_ttl.lifetime([], None) |> should.equal(None)
}
