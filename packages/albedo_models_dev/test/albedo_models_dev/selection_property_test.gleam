//// Which facts a model gets when several models.dev providers list it
//// (models.md "Catalog lookup"). An endpoint whose host is one provider's API
//// gets that provider's facts; a gateway no provider names gets the smallest
//// known context window, an output limit only when the known limits agree,
//// and the modalities and efforts every reporting provider shares. The
//// defects: a gateway borrowing one provider's larger window or output limit,
//// or a capability one provider lacks; an endpoint given another provider's
//// facts.

import albedo_model as types
import albedo_models_dev/catalog
import albedo_property
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import qcheck.{type Generator}

type Listing {
  Listing(
    context: Option(Int),
    output: Option(Int),
    modalities: List(String),
    efforts: List(String),
  )
}

pub fn a_gateway_gets_only_the_facts_every_provider_supports_test() -> Nil {
  use listings <- albedo_property.run(
    300,
    qcheck.generic_list(listing(), qcheck.bounded_int(1, 3)),
  )
  let prepared = prepare(listings)
  let assert Ok(candidates) = dict.get(prepared.index, "m")
  let assert Ok(info) =
    catalog.select(candidates, prepared.providers, "gateway.example")
  let contexts =
    list.filter_map(listings, fn(l) { option.to_result(l.context, Nil) })
  assert info.context_tokens
    == case contexts {
      [] -> None
      _ -> Some(list.fold(contexts, 1_000_000_000, int.min))
    }
  let outputs =
    list.filter_map(listings, fn(l) { option.to_result(l.output, Nil) })
    |> list.unique
  assert info.max_output_tokens
    == case outputs {
      [one] -> Some(one)
      _ -> None
    }
  assert set.from_list(info.input_modalities)
    == shared(list.map(listings, fn(l) { l.modalities }))
  assert set.from_list(list.map(info.efforts, types.effort_name))
    == shared(list.map(listings, fn(l) { l.efforts }))
}

pub fn an_endpoint_gets_its_own_providers_facts_test() -> Nil {
  use #(listings, pick) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.generic_list(listing(), qcheck.bounded_int(1, 3)),
      qcheck.small_non_negative_int(),
    ),
  )
  let index = pick % list.length(listings)
  let assert Ok(own) = list.drop(listings, index) |> list.first
  let prepared = prepare(listings)
  let assert Ok(candidates) = dict.get(prepared.index, "m")
  let assert Ok(info) =
    catalog.select(candidates, prepared.providers, host(index))
  assert info.context_tokens == own.context
  assert info.max_output_tokens == own.output
  assert info.input_modalities == own.modalities
  assert list.map(info.efforts, types.effort_name) == own.efforts
}

/// Empty lists are unknown, so only providers that report one constrain it.
fn shared(lists: List(List(String))) -> set.Set(String) {
  case list.filter(lists, fn(items) { items != [] }) {
    [] -> set.new()
    [first, ..rest] ->
      list.fold(rest, set.from_list(first), fn(acc, items) {
        set.intersection(acc, set.from_list(items))
      })
  }
}

fn prepare(listings: List(Listing)) -> catalog.Prepared {
  let providers =
    list.index_map(listings, fn(listing, index) {
      #(
        "p" <> int.to_string(index),
        json.object([
          #("api", json.string("https://" <> host(index) <> "/v1")),
          #(
            "models",
            json.object([
              #(
                "m",
                json.object([
                  #("id", json.string("m")),
                  #(
                    "limit",
                    json.object([
                      #("context", json.nullable(listing.context, json.int)),
                      #("output", json.nullable(listing.output, json.int)),
                    ]),
                  ),
                  #(
                    "modalities",
                    json.object([
                      #("input", json.array(listing.modalities, json.string)),
                    ]),
                  ),
                  #(
                    "reasoning_options",
                    json.preprocessed_array(case listing.efforts {
                      [] -> []
                      efforts -> [
                        json.object([
                          #("type", json.string("effort")),
                          #("values", json.array(efforts, json.string)),
                        ]),
                      ]
                    }),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
      )
    })
  let assert Ok(raw) =
    json.parse(json.to_string(json.object(providers)), decode.dynamic)
  let assert Ok(prepared) = catalog.prepare(raw)
  prepared
}

fn host(index: Int) -> String {
  "p" <> int.to_string(index) <> ".example"
}

fn listing() -> Generator(Listing) {
  qcheck.map4(
    qcheck.option_from(one_int([32_000, 200_000, 400_000])),
    qcheck.option_from(one_int([8000, 16_000])),
    subset(["text", "image", "pdf"]),
    subset(["low", "medium", "high"]),
    Listing,
  )
}

/// Members of `items` in their order, each kept or not.
fn subset(items: List(String)) -> Generator(List(String)) {
  qcheck.fixed_length_list_from(qcheck.bool(), list.length(items))
  |> qcheck.map(fn(keep) {
    list.zip(items, keep)
    |> list.filter_map(fn(pair) {
      case pair.1 {
        True -> Ok(pair.0)
        False -> Error(Nil)
      }
    })
  })
}

fn one_int(values: List(Int)) -> Generator(Int) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// ChatGPT's backend is no models.dev API host; it takes OpenAI's facts.
pub fn chatgpt_takes_the_openai_providers_facts_test() -> Nil {
  let assert Ok(raw) =
    json.parse(
      "{\"openai\":{\"api\":\"https://api.openai.example/v1\",\"models\":{\"m\":{\"id\":\"m\",\"limit\":{\"context\":400000,\"output\":8000}}}},\"mirror\":{\"api\":\"https://mirror.example/v1\",\"models\":{\"m\":{\"id\":\"m\",\"limit\":{\"context\":200000,\"output\":16000}}}}}",
      decode.dynamic,
    )
  let assert Ok(prepared) = catalog.prepare(raw)
  let assert Ok(candidates) = dict.get(prepared.index, "m")
  let assert Ok(info) =
    catalog.select(candidates, prepared.providers, "chatgpt.com")
  assert info.context_tokens == Some(400_000)
  assert info.max_output_tokens == Some(8000)
}
