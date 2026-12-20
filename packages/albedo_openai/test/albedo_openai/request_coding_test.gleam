import albedo_http/body
import albedo_openai/request_coding.{Gzip, Zstd}
import gleam/dict
import gleam/option.{None, Some}
import gleam/string_tree

const proxy = "https://proxy.example/v1"

pub fn each_base_url_keeps_its_own_coding_test() -> Nil {
  let assert Ok(codings) =
    request_coding.parse(
      dict.from_list([#(proxy, "zstd"), #("http://10.0.0.2:8080/v1/", "gzip")]),
    )
  assert request_coding.lookup(codings, proxy) == Some(Zstd)
  assert request_coding.lookup(codings, proxy <> "/") == Some(Zstd)
  assert request_coding.lookup(codings, "http://10.0.0.2:8080/v1") == Some(Gzip)
  assert request_coding.lookup(codings, "http://proxy.example/v1") == None
  assert request_coding.lookup(codings, "https://proxy.example/v2") == None
  assert request_coding.lookup(codings, "https://proxy.example:8443/v1") == None
  assert request_coding.lookup(request_coding.none(), proxy) == None
}

pub fn two_spellings_of_one_base_url_are_refused_test() -> Nil {
  let assert Error(reason) =
    request_coding.parse(
      dict.from_list([#(proxy, "zstd"), #(proxy <> "/", "gzip")]),
    )
  assert reason
    == "requestEncodings in config.json lists the same base URL twice"
}

pub fn an_unknown_coding_is_refused_test() -> Nil {
  let refused = fn(name) {
    request_coding.parse(dict.from_list([#(proxy, name)]))
    |> option.from_result
    == None
  }
  assert refused("br")
  assert refused("identity")
  assert refused("ZSTD")
  assert refused("")
}

pub fn a_profile_content_encoding_is_seen_in_any_case_test() -> Nil {
  assert request_coding.sets_encoding([#("Content-Encoding", "identity")])
  assert request_coding.sets_encoding([#("content-encoding", "gzip")])
  assert !request_coding.sets_encoding([#("x-content-encoding", "gzip")])
}

pub fn a_coded_body_carries_its_coding_test() -> Nil {
  let plain = string_tree.from_string("{}")
  assert body.encode(request_coding.encode(Zstd, plain)).0 == Some("zstd")
  assert body.encode(request_coding.encode(Gzip, plain)).0 == Some("gzip")
}
