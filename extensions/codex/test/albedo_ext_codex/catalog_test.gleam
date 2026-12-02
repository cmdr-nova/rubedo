//// Authenticated fixed endpoints cannot use the E2E loopback provider. Scripted
//// HTTP responses and real files catch refresh ordering, retention, and failures.

import albedo_bytes/ids
import albedo_clock
import albedo_ext_codex/catalog
import albedo_ext_codex/extension as codex
import albedo_ext_codex/wire as codex_wire
import albedo_file
import albedo_file/info
import albedo_model as types
import albedo_openai
import albedo_sdk/extension
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// A new directory standing in for the daemon home. The pid keeps a failed
/// run's leftovers apart from another VM's.
fn temporary_home() -> String {
  let home =
    "/tmp/albedo-codex-catalog-"
    <> os_getpid()
    <> "-"
    <> int.to_string(ids.unique_int())
  assert make_dir(home) == ok()
  home
}

fn cleanup(home: String) -> Nil {
  assert del_dir_r(home) == ok()
}

fn cache(home: String) -> String {
  albedo_file.join(home, "codex-models.json")
}

fn seed(home: String, text: String) -> Nil {
  assert write_file(cache(home), bit_array.from_string(text)) == ok()
}

fn read(home: String) -> BitArray {
  let assert Ok(bytes) = albedo_file.read(cache(home))
  bytes
}

/// Puts a directory where the cache file goes, so writing it fails.
fn block_cache(home: String) -> Nil {
  assert make_dir(cache(home)) == ok()
}

fn permissions(home: String) -> Int {
  let assert Ok(info) = info.read(cache(home))
  int.bitwise_and(info.mode, 0o777)
}

/// HTTP answers that `get` returns in order, and the requests it saw.
/// Only the process that made it may call `get` or `calls`.
type Script {
  Script(
    responses: Subject(Result(catalog.Response, Nil)),
    calls: Subject(#(String, List(#(String, String)))),
  )
}

fn script(responses: List(Result(catalog.Response, Nil))) -> Script {
  let script = Script(process.new_subject(), process.new_subject())
  list.each(responses, process.send(script.responses, _))
  script
}

/// A client that records each request and answers with the next scripted
/// response. Running out of responses crashes the caller.
fn get(
  script: Script,
) -> fn(String, List(#(String, String))) -> Result(catalog.Response, Nil) {
  fn(url, headers) {
    process.send(script.calls, #(url, headers))
    let assert Ok(response) = process.receive(script.responses, 0)
    response
  }
}

/// The requests `get` saw since the script was made, oldest first.
fn calls(script: Script) -> List(#(String, List(#(String, String)))) {
  drain(script.calls, [])
}

fn drain(subject: Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid_charlist() -> charlist.Charlist

fn os_getpid() -> String {
  charlist.to_string(os_getpid_charlist())
}

fn response(status: Int, body: String) -> Result(catalog.Response, Nil) {
  Ok(catalog.Response(status, [#("etag", "one")], bit_array.from_string(body)))
}

const upstream =
  "{\"models\":[{\"slug\":\"reasoner\",\"display_name\":\"Reasoner\",\"context_window\":200000,\"max_context_window\":400000,\"input_modalities\":[\"text\",false,\"image\"],\"default_reasoning_level\":\"high\",\"supported_reasoning_levels\":[{\"effort\":\"high\"},{\"effort\":4},{\"effort\":\"low\"}],\"priority\":7},{\"slug\":\"\"},{\"slug\":false},{\"slug\":\"reasoner\",\"display_name\":\"\",\"context_window\":-4,\"max_context_window\":\"wrong\",\"input_modalities\":{},\"visibility\":null,\"priority\":\"wrong\"}]}"

pub fn upstream_rows_keep_valid_duplicates_and_independent_facts_test() -> Bool {
  let assert Ok(rows) =
    json.parse(upstream, {
      use rows <- decode.field("models", decode.list(decode.dynamic))
      decode.success(rows)
    })
  let assert [first, duplicate] = catalog.normalize(rows)
  let assert Some(200_000) = first.context
  let assert Some(400_000) = first.max_context
  let assert ["text", "image"] = first.input
  let assert ["high", "low"] = first.efforts
  let assert Some("high") = first.default_effort
  let assert None = duplicate.default_effort
  let assert 7 = first.priority
  let assert "reasoner" = duplicate.name
  let assert None = duplicate.context
  let assert None = duplicate.max_context
  let assert [] = duplicate.input
  let assert False = duplicate.visible
}

pub fn fast_mode_is_account_scoped_and_old_metadata_is_unknown_test() -> Nil {
  let home = temporary_home()
  let now = albedo_clock.os_system_ms()
  seed(
    home,
    json.to_string(
      json.object([
        #("clientVersion", json.string("1.2.3")),
        #("versionCheckedAt", json.int(now)),
        #(
          "accounts",
          json.object([
            #(
              "fast-account",
              json.object([
                #("fetchedAt", json.int(now)),
                #("clientVersion", json.string("1.2.3")),
                #("accessHash", json.string(catalog.access_hash("access"))),
                #(
                  "models",
                  json.array(
                    [
                      json.object([
                        #("slug", json.string("reasoner")),
                        #(
                          "service_tiers",
                          json.array(
                            [
                              json.object([
                                #("id", json.string("priority")),
                                #("name", json.string("Fast")),
                              ]),
                            ],
                            fn(value) { value },
                          ),
                        ),
                      ]),
                    ],
                    fn(value) { value },
                  ),
                ),
              ]),
            ),
            #(
              "standard-account",
              json.object([
                #("fetchedAt", json.int(now)),
                #("clientVersion", json.string("1.2.3")),
                #("accessHash", json.string(catalog.access_hash("access"))),
                #(
                  "models",
                  json.array(
                    [
                      json.object([
                        #("slug", json.string("reasoner")),
                        #("service_tiers", json.array([], fn(value) { value })),
                      ]),
                    ],
                    fn(value) { value },
                  ),
                ),
              ]),
            ),
            #(
              "legacy-account",
              json.object([
                #("fetchedAt", json.int(now)),
                #("clientVersion", json.string("1.2.3")),
                #("accessHash", json.string(catalog.access_hash("access"))),
                #(
                  "models",
                  json.array(
                    [
                      json.object([#("slug", json.string("reasoner"))]),
                    ],
                    fn(value) { value },
                  ),
                ),
              ]),
            ),
            #(
              "malformed-account",
              json.object([
                #("fetchedAt", json.int(now)),
                #("clientVersion", json.string("1.2.3")),
                #("accessHash", json.string(catalog.access_hash("access"))),
                #(
                  "models",
                  json.array(
                    [
                      json.object([
                        #("slug", json.string("reasoner")),
                        #(
                          "service_tiers",
                          json.array(
                            [json.object([#("name", json.string("Fast"))])],
                            fn(value) { value },
                          ),
                        ),
                      ]),
                    ],
                    fn(value) { value },
                  ),
                ),
              ]),
            ),
          ]),
        ),
      ]),
    ),
  )
  let http = script([])
  let assert extension.FastAvailable(
    mode: "priority",
    source: "fresh Codex model catalog for selected ChatGPT account",
  ) = catalog.fast_mode(home, "access", "fast-account", "reasoner")
  let assert extension.FastUnavailable(_) =
    catalog.fast_mode(home, "access", "standard-account", "reasoner")
  let assert extension.FastUnknown(_) =
    catalog.fast_mode(home, "access", "legacy-account", "reasoner")
  let assert extension.FastUnknown(_) =
    catalog.fast_mode(home, "access", "malformed-account", "reasoner")
  let assert extension.FastUnknown(_) =
    catalog.fast_mode(home, "access", "fast-account", "not-listed")
  let assert Ok(malformed_rows) =
    json.parse(
      "{\"models\":[{\"slug\":\"reasoner\",\"service_tiers\":[{\"name\":\"Fast\"}]}]}",
      {
        use rows <- decode.field("models", decode.list(decode.dynamic))
        decode.success(rows)
      },
    )
  let assert [malformed] = catalog.normalize(malformed_rows)
  let assert None = malformed.service_tiers
  let assert [] = calls(http)
  cleanup(home)
}

pub fn refresh_orders_version_freshness_and_conditional_requests_test() -> Nil {
  let home = temporary_home()
  let http =
    script([response(200, "{\"version\":\"1.2.3\"}"), response(200, upstream)])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 1000, 10_000, get(http))
  let assert ["reasoner"] = catalog.listed(home, ["account"])
  let assert Some(info) = catalog.lookup(home, "endpoint", "reasoner")
  let assert Some(200_000) = info.context_tokens
  let assert [types.Low, types.High] = info.efforts
  let assert Some(types.High) = info.default_effort
  assert info.default_effort_source == "albedo"
  // Medium, which the model does not list, goes out as its nearest level
  // below; a model the backend does not list takes none.
  let asked =
    types.Request(
      ..albedo_openai.request("reasoner", []),
      options: types.Options(..types.defaults, effort: Some(types.Medium)),
    )
  let assert Some(types.Low) =
    extension.within_listed_efforts(asked, Some(info)).options.effort
  let assert None =
    catalog.lookup(home, "endpoint", "unlisted")
    |> extension.within_listed_efforts(asked, _)
    |> fn(sent) { sent.options.effort }
  let assert 384 = permissions(home)
  let before = read(home)
  let http = script([])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 1000, 10_001, get(http))
  let assert [] = calls(http)
  let assert True = read(home) == before
  let http =
    script([response(200, "{\"version\":\"1.2.3\"}"), response(304, "")])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 0, 10_002, get(http))
  let assert [_, #(_, headers)] = calls(http)
  let assert True = list.contains(headers, #("if-none-match", "one"))
  let assert ["reasoner"] = catalog.listed(home, ["account"])
  let http =
    script([response(200, "{\"version\":\"2.0.0\"}"), response(304, "")])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 1000, 11_002, get(http))
  let assert [_, #(url, headers)] = calls(http)
  let assert True = string.ends_with(url, "client_version=2.0.0")
  let assert False =
    list.any(headers, fn(header) { header.0 == "if-none-match" })
  cleanup(home)
}

pub fn untouched_malformed_accounts_survive_and_presentation_stays_strict_test() -> Nil {
  let home = temporary_home()
  seed(
    home,
    "{\"accounts\":{\"broken\":{\"models\":[{\"slug\":42}]},\"account\":{\"models\":[{\"slug\":\"old\"}]}}}",
  )
  let http =
    script([response(200, "{\"version\":\"1.2.3\"}"), response(200, upstream)])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 0, 10_000, get(http))
  let assert [] = catalog.listed(home, ["account"])
  let assert Ok([42]) =
    json.parse_bits(
      read(home),
      decode.at(
        ["accounts", "broken", "models"],
        decode.list({
          use slug <- decode.field("slug", decode.int)
          decode.success(slug)
        }),
      ),
    )
  cleanup(home)
}

pub fn failed_models_save_version_but_preserve_models_and_error_precedence_test() -> Nil {
  let home = temporary_home()
  seed(
    home,
    "{\"accounts\":{\"account\":{\"models\":[{\"slug\":\"old\"}],\"clientVersion\":\"1.0.0\",\"etag\":\"old-tag\"}},\"clientVersion\":\"1.0.0\"}",
  )
  let http =
    script([response(200, "{\"version\":\"2.0.0\"}"), response(503, "")])
  let assert Error("Codex model list returned HTTP 503") =
    catalog.refresh_at(home, "access", "account", 0, 10_000, get(http))
  let assert ["old"] = catalog.listed(home, ["account"])
  let assert Ok("2.0.0") =
    json.parse_bits(read(home), decode.at(["clientVersion"], decode.string))
  let http = script([Error(Nil), response(304, "")])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 0, 10_001, get(http))
  let assert [_, #(url, _)] = calls(http)
  let assert True = string.ends_with(url, "client_version=2.0.0")
  let http =
    script([response(200, "{\"version\":\"3.0.0\"}"), response(200, "{")])
  let assert Error("Codex model list is not valid") =
    catalog.refresh_at(home, "access", "account", 0, 10_002, get(http))
  let assert ["old"] = catalog.listed(home, ["account"])
  let assert Ok("3.0.0") =
    json.parse_bits(read(home), decode.at(["clientVersion"], decode.string))
  cleanup(home)
  let blocked = temporary_home()
  block_cache(blocked)
  let http = script([Error(Nil), response(200, upstream)])
  let assert Error("Codex model cache could not be written") =
    catalog.refresh_at(blocked, "access", "account", 0, 10_000, get(http))
  let assert [_, #(url, _)] = calls(http)
  let assert True = string.ends_with(url, "client_version=0.157.1")
  let http = script([Error(Nil), Error(Nil)])
  let assert Error("Codex model list request failed") =
    catalog.refresh_at(blocked, "access", "account", 0, 10_000, get(http))
  cleanup(blocked)
}

pub fn version_check_precedes_fresh_entry_and_same_version_returns_without_write_test() -> Nil {
  let home = temporary_home()
  seed(
    home,
    "{\"clientVersion\":\"1.0.0\",\"versionCheckedAt\":1000,\"accounts\":{\"account\":{\"fetchedAt\":1999,\"clientVersion\":\"1.0.0\",\"accessHash\":\""
      <> catalog.access_hash("access")
      <> "\",\"etag\":\"old\",\"models\":[{\"slug\":\"old\"}]}}}",
  )
  let before = read(home)
  let http = script([response(200, "{\"version\":\"1.0.0\"}")])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 1000, 2000, get(http))
  let assert [_] = calls(http)
  let assert True = before == read(home)
  let http =
    script([
      response(200, "{\"version\":\"2.0.0\"}"),
      response(200, "{\"models\":[]}"),
    ])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 1000, 2000, get(http))
  let assert [_, #(_, headers)] = calls(http)
  let assert False = list.contains(headers, #("if-none-match", "old"))
  let assert [] = catalog.listed(home, ["account"])
  cleanup(home)
}

pub fn not_modified_retains_models_and_updates_metadata_before_replacement_test() -> Nil {
  let home = temporary_home()
  seed(
    home,
    "{\"clientVersion\":\"1.0.0\",\"versionCheckedAt\":1000,\"accounts\":{\"account\":{\"fetchedAt\":1000,\"clientVersion\":\"1.0.0\",\"etag\":\"old\",\"models\":[{\"slug\":\"hidden\",\"visible\":false}]}}}",
  )
  let http =
    script([response(200, "{\"version\":\"1.0.0\"}"), response(304, "")])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 0, 2000, get(http))
  let assert Ok(2000) =
    json.parse_bits(
      read(home),
      decode.at(["accounts", "account", "fetchedAt"], decode.int),
    )
  let assert Ok("1.0.0") =
    json.parse_bits(
      read(home),
      decode.at(["accounts", "account", "clientVersion"], decode.string),
    )
  let assert [] = catalog.listed(home, ["account"])
  let assert Some(info) = catalog.lookup(home, "endpoint", "hidden")
  let assert "hidden" = info.model
  let http =
    script([response(200, "{\"version\":\"2.0.0\"}"), response(200, upstream)])
  let assert Ok(Nil) =
    catalog.refresh_at(home, "access", "account", 0, 2001, get(http))
  let assert Ok(2001) =
    json.parse_bits(
      read(home),
      decode.at(["accounts", "account", "fetchedAt"], decode.int),
    )
  let assert Ok("2.0.0") =
    json.parse_bits(
      read(home),
      decode.at(["accounts", "account", "clientVersion"], decode.string),
    )
  cleanup(home)
}

/// A Blue intent cannot reuse another account's catalog, an old bearer, or stale metadata.
pub fn blue_capability_tracks_exact_account_and_bearer_test() -> Nil {
  let home = temporary_home()
  let blue =
    "{\"models\":[{\"slug\":\"reasoner\",\"available_access_programs\":{\"cyber\":[\"daybreak_blue\"]}}]}"
  let standard =
    "{\"models\":[{\"slug\":\"reasoner\",\"available_access_programs\":{\"cyber\":[]}}]}"
  let http =
    script([response(200, "{\"version\":\"1.2.3\"}"), response(200, blue)])
  let assert Ok(["reasoner"]) =
    catalog.blue_models_at(home, "bearer-one", "account-one", 10_000, get(http))
  let http = script([])
  let assert Ok(["reasoner"]) =
    catalog.blue_models_at(home, "bearer-one", "account-one", 10_001, get(http))
  let assert [] = calls(http)
  let http = script([response(200, standard)])
  let assert Ok([]) =
    catalog.blue_models_at(home, "bearer-one", "account-two", 10_002, get(http))
  let assert [#(_, headers)] = calls(http)
  let assert False =
    list.any(headers, fn(header) { header.0 == "if-none-match" })
  let http = script([response(200, standard)])
  let assert Ok([]) =
    catalog.blue_models_at(home, "bearer-two", "account-one", 10_003, get(http))
  let assert [#(_, changed_headers)] = calls(http)
  let assert False =
    list.any(changed_headers, fn(header) { header.0 == "if-none-match" })
  let http = script([response(200, blue)])
  let assert Ok(["reasoner"]) =
    catalog.blue_models_at(home, "bearer-one", "account-one", 10_004, get(http))
  let assert [#(_, restored_headers)] = calls(http)
  let assert False =
    list.any(restored_headers, fn(header) { header.0 == "if-none-match" })
  let http = script([response(200, "{\"version\":\"1.2.3\"}"), Error(Nil)])
  let assert Error("Codex model list request failed") =
    catalog.blue_models_at(
      home,
      "bearer-one",
      "account-one",
      3_700_005,
      get(http),
    )
  cleanup(home)
}

/// A rotated attempt must recheck its own account/bearer before any Blue wire request.
pub fn blue_request_gate_rejects_rotation_bearer_change_and_provider_failure_test() -> Nil {
  let home = temporary_home()
  let blue =
    "{\"models\":[{\"slug\":\"reasoner\",\"available_access_programs\":{\"cyber\":[\"daybreak_blue\"]}}]}"
  let standard =
    "{\"models\":[{\"slug\":\"reasoner\",\"available_access_programs\":{\"cyber\":[]}}]}"
  let request = albedo_openai.request("reasoner", [types.User("hello")])
  let verify = fn(http) {
    fn(home, bearer, account, model) {
      catalog.blue_model_at(home, bearer, account, model, 10_000, get(http))
    }
  }
  let first =
    codex_wire.Client(
      albedo_openai.Client(types.Responses, "", "bearer-one", 1000, 1_000_000),
      "account-one",
      "s",
    )
  let rotated =
    codex_wire.Client(
      ..first,
      connection: albedo_openai.Client(
        ..first.connection,
        api_key: "bearer-two",
      ),
      account_id: "account-two",
    )
  let replaced =
    codex_wire.Client(
      ..first,
      connection: albedo_openai.Client(
        ..first.connection,
        api_key: "replaced-bearer",
      ),
    )
  let http =
    script([response(200, "{\"version\":\"1.2.3\"}"), response(200, blue)])
  let assert Ok(allowed) =
    codex.request_for_cyber_with(
      home,
      first,
      request,
      Some("daybreak_blue"),
      verify(http),
    )
  let assert Some("daybreak_blue") = allowed.options.cyber_access
  // Auto-summary is another session-model request. Its Blue-only input must
  // pass the same account-scoped gate, never a Standard fallback stream.
  let summary =
    albedo_openai.request("reasoner", [types.User("Blue-only summary context")])
  let assert Ok(summary_blue) =
    codex.request_for_cyber_with(
      home,
      first,
      summary,
      Some("daybreak_blue"),
      verify(http),
    )
  let assert Some("daybreak_blue") = summary_blue.options.cyber_access
  let http = script([response(200, standard)])
  let assert Error(types.InvalidRequest(_)) =
    codex.request_for_cyber_with(
      home,
      rotated,
      summary,
      Some("daybreak_blue"),
      verify(http),
    )
  let http = script([response(200, standard)])
  let assert Error(types.InvalidRequest(_)) =
    codex.request_for_cyber_with(
      home,
      replaced,
      request,
      Some("daybreak_blue"),
      verify(http),
    )
  let http = script([response(200, "{\"version\":\"1.2.3\"}"), Error(Nil)])
  let failure_verify = fn(home, bearer, account, model) {
    catalog.blue_model_at(home, bearer, account, model, 3_700_001, get(http))
  }
  let assert Error(types.InvalidRequest(reason)) =
    codex.request_for_cyber_with(
      home,
      first,
      request,
      Some("daybreak_blue"),
      failure_verify,
    )
  let assert True = string.starts_with(reason, "cannot verify Daybreak Blue")
  let assert Ok(ordinary) =
    codex.request_for_cyber_with(home, rotated, request, None, verify(http))
  let assert None = ordinary.options.cyber_access
  cleanup(home)
}

pub fn blue_known_model_survives_unrelated_legacy_row_test() -> Nil {
  let home = temporary_home()
  let mixed =
    "{\"models\":[{\"slug\":\"eligible\",\"available_access_programs\":{\"cyber\":[\"daybreak_blue\"]}},{\"slug\":\"legacy\"}]}"
  let http =
    script([
      response(200, "{\"version\":\"1.2.3\"}"),
      response(200, mixed),
      response(200, mixed),
    ])
  let assert Ok(["eligible"]) =
    catalog.blue_models_at(home, "bearer", "account", 10_000, get(http))
  let assert [_, _, #(_, headers)] = calls(http)
  let assert False =
    list.any(headers, fn(header) { header.0 == "if-none-match" })
  cleanup(home)
}

pub fn blue_catalog_legacy_rows_are_one_batch_refresh_not_n_calls_test() -> Nil {
  let home = temporary_home()
  let legacy =
    "{\"models\":[{\"slug\":\"legacy-0\"},{\"slug\":\"legacy-1\"},{\"slug\":\"legacy-2\"},{\"slug\":\"legacy-3\"},{\"slug\":\"legacy-4\"},{\"slug\":\"legacy-5\"},{\"slug\":\"legacy-6\"},{\"slug\":\"legacy-7\"},{\"slug\":\"legacy-8\"},{\"slug\":\"legacy-9\"},{\"slug\":\"legacy-10\"},{\"slug\":\"legacy-11\"},{\"slug\":\"legacy-12\"},{\"slug\":\"legacy-13\"},{\"slug\":\"legacy-14\"},{\"slug\":\"legacy-15\"},{\"slug\":\"legacy-16\"},{\"slug\":\"legacy-17\"},{\"slug\":\"legacy-18\"},{\"slug\":\"legacy-19\"},{\"slug\":\"legacy-20\"},{\"slug\":\"legacy-21\"},{\"slug\":\"legacy-22\"},{\"slug\":\"legacy-23\"}]}"
  let http =
    script([
      response(200, "{\"version\":\"1.2.3\"}"),
      response(200, legacy),
      response(200, legacy),
    ])
  let assert Ok(statuses) =
    catalog.blue_statuses_at(home, "bearer", "account", 10_000, get(http))
  let assert 24 = list.length(statuses)
  let assert True = list.all(statuses, fn(row) { row.1 == None })
  let assert [_, _, #(_, headers)] = calls(http)
  let assert False =
    list.any(headers, fn(header) { header.0 == "if-none-match" })
  cleanup(home)
}

pub fn blue_catalog_mixed_rows_preserve_known_and_unknown_test() -> Nil {
  let home = temporary_home()
  let mixed =
    "{\"models\":[{\"slug\":\"eligible\",\"available_access_programs\":{\"cyber\":[\"daybreak_blue\"]}},{\"slug\":\"unsupported\",\"available_access_programs\":{\"cyber\":[]}},{\"slug\":\"legacy\"}]}"
  let http =
    script([
      response(200, "{\"version\":\"1.2.3\"}"),
      response(200, mixed),
      response(200, mixed),
    ])
  let assert Ok([
    #("eligible", Some(True)),
    #("unsupported", Some(False)),
    #("legacy", None),
  ]) = catalog.blue_statuses_at(home, "bearer", "account", 10_000, get(http))
  let assert [_, _, _] = calls(http)
  cleanup(home)
}

pub fn blue_catalog_failed_legacy_refresh_keeps_known_rows_test() -> Nil {
  let home = temporary_home()
  let mixed =
    "{\"models\":[{\"slug\":\"eligible\",\"available_access_programs\":{\"cyber\":[\"daybreak_blue\"]}},{\"slug\":\"legacy\"}]}"
  let http =
    script([
      response(200, "{\"version\":\"1.2.3\"}"),
      response(200, mixed),
      Error(Nil),
    ])
  let assert Ok([#("eligible", Some(True)), #("legacy", None)]) =
    catalog.blue_statuses_at(home, "bearer", "account", 10_000, get(http))
  let assert [_, _, _] = calls(http)
  cleanup(home)
}

pub fn blue_metadata_absence_is_unknown_not_confirmed_unsupported_test() -> Nil {
  let home = temporary_home()
  let http =
    script([
      response(200, "{\"version\":\"1.2.3\"}"),
      response(200, upstream),
      response(200, upstream),
    ])
  let assert Error(
    "ChatGPT account catalog does not advertise cyber-access metadata",
  ) = catalog.blue_models_at(home, "bearer", "account", 10_000, get(http))
  let assert [_, _, #(_, headers)] = calls(http)
  let assert False =
    list.any(headers, fn(header) { header.0 == "if-none-match" })
  cleanup(home)
}

/// Signing an account out keeps its cached list, which the picker then
/// offered though no account could serve it.
pub fn a_signed_out_accounts_cached_models_are_not_listed_test() -> Nil {
  let home = temporary_home()
  seed(
    home,
    "{\"accounts\":{\"gone\":{\"models\":[{\"slug\":\"left-behind\"}]},\"here\":{\"models\":[{\"slug\":\"served\"}]}}}",
  )
  assert catalog.listed(home, ["here"]) == ["served"]
  assert catalog.listed(home, []) == []
  // A session already on the model still reads its facts.
  let assert Some(_) = catalog.lookup(home, "endpoint", "left-behind")
  cleanup(home)
}
