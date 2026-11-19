//// The wildcard retry algorithm must agree with exhaustive small-pattern
//// matching, including overlapping wildcard retries. HTTP E2E cannot cover
//// this combinatorial space or reliably catch exponential work regressions.
//// Layer permutations also catch replacement-order and invalid-shadowing bugs,
//// and section lookups catch one section's entry shadowing another's, without
//// relying on the daemon-wide file cache or background fetch timing.

import albedo_sdk/cache_ttl
import albedo_sdk/context_limits
import albedo_sdk/model_facts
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
      model_facts.matches_glob(pattern, value)
      |> should.equal(exhaustive(
        string.to_graphemes(pattern),
        string.to_graphemes(value),
      ))
    })
  })
}

pub fn repeated_wildcards_fail_without_exponential_backtracking_test() -> Nil {
  let pattern = string.repeat("*a", 24) <> "b"
  model_facts.matches_glob(pattern, string.repeat("a", 48))
  |> should.be_false
}

pub fn wildcard_matches_unicode_graphemes_and_only_star_is_special_test() -> Nil {
  model_facts.matches_glob("É*👩‍💻?", "éclair👩‍💻?") |> should.be_true
  model_facts.matches_glob("é*", "éclair") |> should.be_true
  model_facts.matches_glob("a?", "ab") |> should.be_false
  model_facts.matches_glob("[ab]", "a") |> should.be_false
}

fn object(fields: List(#(String, dynamic.Dynamic))) -> dynamic.Dynamic {
  fields
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}

fn entry(id: String, policy: String) -> dict.Dict(String, dynamic.Dynamic) {
  dict.from_list([
    #("id", dynamic.string(id)),
    #("cache", object([#("policy", dynamic.string(policy))])),
    #("evidence", dynamic.string("measured")),
  ])
}

fn cache(
  layers: List(#(String, List(dict.Dict(String, dynamic.Dynamic)))),
) -> List(cache_ttl.Entry) {
  model_facts.merge_layers(layers)
  |> model_facts.decode_section("cache", cache_ttl.entry_decoder(), [])
  |> fn(table: model_facts.Table(cache_ttl.Entry)) { table.entries }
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
      cache([#("default", defaults), #("remote", remote), #("local", local)])
      |> list.map(fn(e) { #(e.id, e.layer, e.policy) })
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
  cache([
    #("default", [entry("specific", "fixed"), entry("general", "evict")]),
    #("local", [entry("general", "invalid")]),
  ])
  |> list.map(fn(e) { #(e.id, e.layer, e.policy) })
  |> should.equal([#("specific", "default", cache_ttl.Fixed)])
}

pub fn an_entry_without_a_section_leaves_that_sections_lookup_alone_test() -> Nil {
  let gemini =
    dict.from_list([
      #("id", dynamic.string("gemini")),
      #("match", object([#("model", dynamic.string("gemini-*"))])),
      #("media", object([])),
    ])
  let entries =
    cache([#("default", [entry("implicit", "evict")]), #("local", [gemini])])
  model_facts.first(entries, fn(e) { e.match }, "", "", "gemini-3")
  |> option.map(fn(e) { e.id })
  |> should.equal(Some("implicit"))
}

pub fn entries_in_the_old_table_shapes_read_as_their_section_test() -> Nil {
  let assert Ok(layer) =
    object([
      #(
        "entries",
        dynamic.list([
          object([
            #("id", dynamic.string("old-cache")),
            #("policy", dynamic.string("fixed")),
            #("tiers", dynamic.list([object([#("seconds", dynamic.int(60))])])),
            #("evidence", dynamic.string("measured")),
          ]),
          object([
            #("id", dynamic.string("old-context")),
            #("contextTokens", dynamic.int(100_000)),
            #("note", dynamic.string("kept")),
          ]),
        ]),
      ),
    ])
    |> model_facts.validate_layer
  let merged = model_facts.merge_layers([#("cache-ttl", layer)])
  let cached =
    model_facts.decode_section(merged, "cache", cache_ttl.entry_decoder(), [])
  list.map(cached.entries, fn(e) { #(e.id, e.layer, e.policy, e.tiers) })
  |> should.equal([
    #(
      "old-cache",
      "cache-ttl",
      cache_ttl.Fixed,
      Some([cache_ttl.Tier(60, None)]),
    ),
  ])
  let context =
    model_facts.decode_section(
      merged,
      "context",
      context_limits.entry_decoder(),
      [],
    )
  list.map(context.entries, fn(e) { #(e.id, e.context_tokens, e.note) })
  |> should.equal([#("old-context", 100_000, "kept")])
}
