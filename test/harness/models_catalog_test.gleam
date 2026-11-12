//// Catalog parser edge cases hidden by provider overrides and picker filtering.
//// These pin external-data distinctions that would otherwise need a daemon
//// restart per malformed scalar, rather than retesting ordinary model lookup.

import albedo/harness/extensions/models/catalog
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn prepare(source: String) -> catalog.Prepared {
  let assert Ok(raw) = json.parse(source, decode.dynamic)
  let assert Ok(prepared) = catalog.prepare(raw)
  prepared
}

pub fn cached_empty_objects_and_malformed_efforts_are_distinct_test() -> Nil {
  let cached = prepare("{}")
  dict.size(cached.index) |> should.equal(0)
  catalog.compact(bit_array.from_string("{}")) |> should.be_error
  catalog.compact(bit_array.from_string("{\"p\":{\"models\":{}}}"))
  |> should.be_ok
  use malformed <- list.each(["null", "{}", "1", "\"effort\""])
  let source =
    "{\"p\":{\"models\":{\"m\":{\"reasoning_options\":" <> malformed <> "}}}}"
  let assert Ok(raw) = json.parse(source, decode.dynamic)
  catalog.prepare(raw) |> should.be_error
  // Fetching retains this field; failure belongs to cached interpretation.
  catalog.compact(bit_array.from_string(source)) |> should.be_ok
}

pub fn qualified_keys_keep_alias_candidates_and_raw_metadata_test() -> Nil {
  let prepared =
    prepare(
      "{\"p\":{\"api\":7,\"models\":{\"a/m\":{\"id\":\"renamed\",\"limit\":{\"context\":1,\"output\":1.0},\"reasoning_options\":[{\"type\":\"effort\",\"values\":[7]},{\"type\":\"effort\",\"values\":[\"high\"]}]},\"b/m\":null}}}",
    )
  let assert Ok(provider) = dict.get(prepared.providers, "p")
  provider.3 |> should.equal(["b/m", "renamed"])
  let assert Ok(candidates) = dict.get(prepared.index, "m")
  list.length(candidates) |> should.equal(2)
  let assert Ok(#(_, model)) =
    list.find(candidates, fn(entry) { entry.1.0 == "renamed" })
  decode.run(model.1, decode.int) |> should.equal(Ok(1))
  decode.run(model.2, decode.float) |> should.equal(Ok(1.0))
  model.4 |> should.equal([])
  // An invalid API does not prevent an unattributed metadata answer.
  let assert Ok(info) = catalog.select(candidates, prepared.providers, "")
  info.context_tokens |> should.equal(Some(1))
  catalog.select_provider(candidates, prepared.providers, "p")
  |> should.be_error
  prepared.replacement |> should.equal(None)
}
