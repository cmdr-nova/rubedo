//// A media section that states only `maxImages` must not hide the fidelity
//// of an entry below it, nor one without `maxImages` hide a count; the
//// shipped Fireworks count reaches every model on its host and no other.

import albedo_model as types
import albedo_sdk/media_facts
import albedo_sdk/model_facts
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}

fn entry(
  id: String,
  host: String,
  media: List(#(String, Dynamic)),
) -> dict.Dict(String, Dynamic) {
  let match = case host {
    "" -> object([])
    _ -> object([#("host", dynamic.string(host))])
  }
  dict.from_list([
    #("id", dynamic.string(id)),
    #("match", match),
    #("media", object(media)),
  ])
}

fn audio_media() -> #(String, Dynamic) {
  #(
    "audio",
    object([#("rate", dynamic.int(24_000)), #("kbps", dynamic.int(64))]),
  )
}

fn entries(raw: List(dict.Dict(String, Dynamic))) -> List(media_facts.Entry) {
  model_facts.merge_layers([#("default", raw)])
  |> model_facts.decode_section("media", media_facts.entry_decoder(), [])
  |> fn(table: model_facts.Table(media_facts.Entry)) { table.entries }
}

fn facts(
  entries: List(media_facts.Entry),
  endpoint: String,
) -> media_facts.Facts {
  media_facts.facts(entries, "openai", endpoint, "any-model", True)
}

const copies =
  types.Fidelity(Some(types.AudioCopy([], 24_000, 64)), None, None, None)

pub fn a_count_and_a_fidelity_do_not_shadow_each_other_test() -> Nil {
  let cap = #("maxImages", dynamic.int(120))
  let capped =
    entries([
      entry("cap", "api.fireworks.ai", [cap]),
      entry("copies", "", [audio_media()]),
    ])
  assert facts(capped, "https://api.fireworks.ai/inference/v1")
    == media_facts.Facts(copies, Some(120))
  assert facts(capped, "https://api.openai.com/v1")
    == media_facts.Facts(copies, None)
  let below =
    entries([
      entry("copies", "", [audio_media()]),
      entry("cap", "api.fireworks.ai", [cap]),
    ])
  assert facts(below, "https://api.fireworks.ai/inference/v1")
    == media_facts.Facts(copies, Some(120))
  // an empty section still states full fidelity, as before maxImages.
  let whole =
    entries([entry("whole", "", []), entry("copies", "", [audio_media()])])
  assert facts(whole, "https://api.fireworks.ai/inference/v1")
    == media_facts.Facts(types.full_fidelity, None)
}

pub fn a_count_below_one_is_left_out_test() -> Nil {
  let zero = entries([entry("zero", "", [#("maxImages", dynamic.int(0))])])
  assert zero == []
}

pub fn the_shipped_fireworks_count_covers_its_host_only_test() -> Nil {
  let assert Ok(text) = read_file("../../apps/albedo/priv/model-facts.json")
  let assert Ok(raw) = json.parse_bits(text, decode.dynamic)
  let assert Ok(layer) = model_facts.validate_layer(raw)
  let shipped = entries(layer)
  let fireworks = fn(model) {
    media_facts.facts(
      shipped,
      "some-profile",
      "https://api.fireworks.ai/inference/v1",
      model,
      True,
    )
  }
  assert { fireworks("accounts/fireworks/models/kimi-k2p5") }.max_images
    == Some(120)
  assert { fireworks("gemini-3-pro") }.max_images == Some(120)
  let elsewhere =
    media_facts.facts(shipped, "x", "https://example.com", "gemini-3-pro", True)
  assert { fireworks("gemini-3-pro") }.fidelity == elsewhere.fidelity
  assert elsewhere.fidelity != types.full_fidelity
  assert { facts(shipped, "https://fireworks.ai.example.com/v1") }.max_images
    == None
  assert { facts(shipped, "https://api.openai.com/v1") }.max_images == None
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)
