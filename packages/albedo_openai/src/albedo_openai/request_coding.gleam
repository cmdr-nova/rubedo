//// Request body codings a profile opts into with `requestEncodings`, shared by
//// the OpenAI-compatible and Anthropic API extensions. Model requests to that
//// base go out coded. Token counts and file uploads stay plain.

import albedo_http/body
import albedo_openai/catalog
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub type Coding {
  Zstd
  Gzip
}

/// Base URLs without trailing slashes, and their coding.
pub opaque type Codings {
  Codings(Dict(String, Coding))
}

pub fn none() -> Codings {
  Codings(dict.new())
}

/// Parses saved `requestEncodings`. Two keys naming one base, such as `/v1`
/// and `/v1/`, are refused.
pub fn parse(saved: Dict(String, String)) -> Result(Codings, String) {
  dict.to_list(saved)
  |> list.try_fold(dict.new(), fn(codings, entry) {
    let base = catalog.root(entry.0)
    use coding <- result.try(case entry.1 {
      "zstd" -> Ok(Zstd)
      "gzip" -> Ok(Gzip)
      _ -> Error("requestEncodings in config.json takes zstd or gzip")
    })
    case dict.has_key(codings, base) {
      True ->
        Error("requestEncodings in config.json lists the same base URL twice")
      False -> Ok(dict.insert(codings, base, coding))
    }
  })
  |> result.map(Codings)
}

pub fn lookup(codings: Codings, base_url: String) -> Option(Coding) {
  let Codings(codings) = codings
  dict.get(codings, catalog.root(base_url)) |> option.from_result
}

/// Whether `headers` set their own content-encoding, which keeps a body plain.
pub fn sets_encoding(headers: List(#(String, String))) -> Bool {
  list.any(headers, fn(header) {
    string.lowercase(header.0) == "content-encoding"
  })
}

pub fn encode(coding: Coding, plain: StringTree) -> StringTree {
  case coding {
    Zstd -> body.zstd(plain)
    Gzip -> body.gzip(plain)
  }
}
