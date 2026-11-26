import albedo_ext_searxng/wire
import albedo_property
import albedo_sdk/web_search.{Answer, Source}
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/uri
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn query_round_trip_test() -> Nil {
  use #(text, trailing_slash) <- albedo_property.run(
    50,
    qcheck.tuple2(qcheck.string(), qcheck.bool()),
  )
  let base =
    "https://example.org/prefix"
    <> case trailing_slash {
      True -> "/"
      False -> ""
    }
  let query = "a+b &f=#é " <> text
  let assert Ok(url) = uri.parse(wire.search_url(base, query))
  assert url.path == "/prefix/search"
  let assert Some(parameters) = url.query
  let assert Ok(fields) = uri.parse_query(parameters)
  assert list.contains(fields, #("q", query))
  assert list.contains(fields, #("format", "json"))
}

pub fn json_results_keep_rank_and_optional_metadata_test() -> Nil {
  use #(snippet, limit) <- albedo_property.run(
    50,
    qcheck.tuple2(qcheck.string(), qcheck.bounded_int(1, 3)),
  )
  let first = "https://example.org/one"
  let second = "https://example.org/two"
  let date = "2026-01-01T09:30:00"
  let body =
    json.object([
      #(
        "results",
        json.preprocessed_array([
          json.object([
            #("url", json.string(first)),
            #("title", json.string("One")),
            #("content", json.string(snippet)),
            #("publishedDate", json.string(date)),
          ]),
          json.object([#("url", json.string(first))]),
          json.object([#("url", json.string(second)), #("title", json.null())]),
        ]),
      ),
    ])
    |> json.to_string
    |> bit_array.from_string
  let expected = [
    Source("One", first, snippet, Some(date)),
    Source(second, second, "", None),
  ]
  assert wire.answer(200, body, limit)
    == Ok(Answer("", list.take(expected, limit)))
}
