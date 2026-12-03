//// The proxy lists every saved profile's models with the efforts each takes.
//// Reading the saved profiles again for each entry, under the settings lock,
//// made a listing quadratic in the profiles: 600 profiles took 4.7 s on an
//// idle daemon, and the shared test daemons timed out at 10 s. A reader
//// answers every entry from one read of the saved profiles, the same answers
//// one lookup gives.

import albedo/runtime
import albedo_model as types
import albedo_sdk/extension
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string

const here = "http://127.0.0.1:9/here"

const elsewhere = "http://127.0.0.1:9/elsewhere"

pub fn a_reader_answers_from_one_read_of_the_saved_profiles_test() -> Nil {
  let home =
    "/tmp/albedo-effort-reader-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let _ = make_dir(home)
  let names =
    list.map([0, 1, 2, 3, 4], fn(index) { "p" <> int.to_string(index) })
  save(home, names, here)
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [catalog()])
  let single =
    list.map(names, fn(name) {
      runtime.profile_efforts(host, home, name, "openai", "m")
    })
  assert single == list.repeat([types.High], 5)
  let reader = runtime.profile_efforts_reader(host, home, option.None)
  // A reader that read the profiles again would now see the other endpoint.
  save(home, names, elsewhere)
  assert list.map(names, reader(_, "m")) == single
  assert runtime.profile_efforts_reader(host, home, option.None)("p0", "m")
    == [types.Low]
  runtime.stop(host)
  let _ = del_dir_r(home)
  Nil
}

/// A catalog whose model takes `High` at `here` and `Low` anywhere else.
fn catalog() -> extension.Extension {
  extension.Extension(
    "fixture-catalog",
    "efforts by endpoint",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(id, endpoint) {
          Some(
            extension.ModelInfo(
              ..extension.blank_model(id, "openai"),
              efforts: case endpoint == Some(here) {
                True -> [types.High]
                False -> [types.Low]
              },
            ),
          )
        },
        fn(_, _, _) { extension.Local(["m"]) },
        option.None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn save(home: String, names: List(String), url: String) -> Nil {
  let profiles =
    list.map(names, fn(name) {
      "\""
      <> name
      <> "\":{\"extension\":\"openai\",\"baseUrl\":\""
      <> url
      <> "\",\"model\":\"m\",\"protocol\":\"chat_completions\"}"
    })
  let _ =
    write_file(
      home <> "/config.json",
      "{\"accountsVersion\":2,\"providers\":{"
        <> string.join(profiles, ",")
        <> "}}",
    )
  Nil
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
