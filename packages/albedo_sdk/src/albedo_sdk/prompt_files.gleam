//// Bounded, explicit UTF-8 prompt-file loading; no catalog or session policy.

import albedo_file
import albedo_file/info
import albedo_sdk/prompts
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Read explicit absolute regular files, joining their exact text with two newlines.
pub fn load(paths: List(String)) -> Result(prompts.PromptSet, String) {
  use _ <- result.try(check(
    paths != [] && list.length(paths) <= 32,
    "load_files accepts 1 to 32 paths",
  ))
  use #(text, sources) <- result.try(
    list.try_fold(paths, #("", []), fn(state, path) {
      let #(current, sources) = state
      use _ <- result.try(check(
        string.starts_with(path, "/") && string.code_unit_size(path) <= 4096,
        "prompt file paths must be absolute and at most 4096 bytes",
      ))
      let name = path |> string.split("/") |> list.last |> result.unwrap(path)
      use _ <- result.try(check(
        string.code_unit_size(name) <= 128,
        "prompt file name exceeds 128 bytes",
      ))
      use file_info <- result.try(
        info.read(path)
        |> result.replace_error("cannot inspect prompt file " <> path),
      )
      use _ <- result.try(check(
        file_info.kind == info.Regular,
        "prompt files must be regular files",
      ))
      let separator_bytes = case sources {
        [] -> 0
        _ -> 2
      }
      let remaining =
        1_048_576 - string.code_unit_size(current) - separator_bytes
      use _ <- result.try(check(
        remaining >= 0,
        "prompt files exceed 1 MiB UTF-8",
      ))
      use bytes <- result.try(
        albedo_file.read_prefix(path, remaining + 1)
        |> result.replace_error("cannot read prompt file " <> path),
      )
      use _ <- result.try(check(
        bit_array.byte_size(bytes) <= remaining,
        "prompt files exceed 1 MiB UTF-8",
      ))
      use body <- result.try(
        bit_array.to_string(bytes)
        |> result.replace_error("prompt file is not UTF-8: " <> path),
      )
      let combined = case sources {
        [] -> body
        _ -> current <> "\n\n" <> body
      }
      let source = prompts.Source(name, path, None, None, None)
      Ok(#(combined, list.append(sources, [source])))
    }),
  )
  prompts.validate(prompts.PromptSet(Some(text), None, sources))
}

fn check(condition: Bool, message: String) -> Result(Nil, String) {
  use <- bool.guard(when: condition, return: Ok(Nil))
  Error(message)
}
