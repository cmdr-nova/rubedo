//// The optional `albedo-render` binary built from `native/render`. It runs
//// as a subprocess, so a crash is an error, never a daemon loss. Give each
//// render its own scratch directory with `in_scratch`, so concurrent renders
//// cannot collide. Snapcompact renders frames through it, and requests fit
//// oversized images with `fit`.

import albedo_env
import albedo_ports
import albedo_ports/subprocess
import albedo_protect
import albedo_sdk/priv
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string

/// How long the renderer may run before its port is closed.
pub const timeout_ms = 30_000

/// One line of the renderer's report.
pub type Line {
  /// `image PATH WxH`: the renderer wrote an image of that size to `path`.
  Image(path: String, width: Int, height: Int)
  /// An empty line.
  Blank
  /// Anything else.
  Unparseable
}

/// The renderer's stdout with stderr merged in, after it exits with status 0.
/// The error says why it could not run, quotes its output when it failed,
/// or reports that it timed out after 30 seconds.
pub fn run(args: List(String)) -> Result(BitArray, String) {
  case executable() {
    Ok(path) -> run_port(path, args, timeout_ms)
    Error(Nil) ->
      Error("albedo-render is not built; run native/render/install.sh")
  }
}

pub fn available() -> Bool {
  result.is_ok(executable())
}

/// The built binary under priv, else `albedo-render` on PATH.
fn executable() -> Result(String, Nil) {
  let built = case priv.directory() {
    Ok(directory) -> join(directory, "bin/albedo-render")
    Error(Nil) -> ""
  }
  case is_file(built) {
    True -> Ok(built)
    False -> subprocess.on_path("albedo-render")
  }
}

/// Reads one line of the renderer's report, without its newline.
pub fn parse_line(line: BitArray) -> Line {
  case bit_array.to_string(line) {
    Ok("") -> Blank
    Ok("image " <> rest) ->
      case list.reverse(string.split(rest, " ")) {
        [dimensions, ..reversed_path] if reversed_path != [] ->
          case string.split_once(dimensions, "x") {
            Ok(#(width, height)) ->
              case int.parse(width), int.parse(height) {
                Ok(width), Ok(height) if width > 0 && height > 0 ->
                  Image(
                    path: string.join(list.reverse(reversed_path), " "),
                    width:,
                    height:,
                  )
                _, _ -> Unparseable
              }
            Error(Nil) -> Unparseable
          }
        _ -> Unparseable
      }
    _ -> Unparseable
  }
}

/// `data`, an image in base64, scaled so neither edge passes `edge`, as its
/// MIME type, canonical base64, width, height, and decoded size.
pub fn fit(
  data: String,
  edge: Int,
) -> Result(#(String, String, Int, Int, Int), String) {
  use bytes <- result.try(
    bit_array.base64_decode(data)
    |> result.replace_error("the image could not be fitted"),
  )
  use #(kind, image, width, height, size) <- result.map(fit_bytes(bytes, edge))
  #(kind, bit_array.base64_encode(image, True), width, height, size)
}

/// `bytes`, an image payload, scaled so neither edge passes `edge`, as its
/// MIME type, decoded bytes, width, height, and byte size.
pub fn fit_bytes(
  bytes: BitArray,
  edge: Int,
) -> Result(#(String, BitArray, Int, Int, Int), String) {
  fit_with_flags(bytes, edge, [])
}

/// `bytes`, an image payload, scaled so neither edge passes `edge` and encoded
/// as lossy WebP, as its MIME type, decoded bytes, width, height, and byte size.
pub fn fit_webp_bytes(
  bytes: BitArray,
  edge: Int,
) -> Result(#(String, BitArray, Int, Int, Int), String) {
  fit_with_flags(bytes, edge, ["--webp"])
}

fn fit_with_flags(
  bytes: BitArray,
  edge: Int,
  extra_flags: List(String),
) -> Result(#(String, BitArray, Int, Int, Int), String) {
  let crashed = "the image could not be fitted"
  use scratch <- in_scratch("albedo-fit-", crashed)
  let input = join(scratch, "in")
  use Nil <- result.try(case write_bytes(input, bytes) == ok() {
    True -> Ok(Nil)
    False -> Error(crashed)
  })
  let args =
    list.append(
      ["--fit", int.to_string(edge), input, "--out", scratch],
      extra_flags,
    )
  use output <- result.try(run(args))
  case parse_line(first_line(output)) {
    Image(path:, width:, height:) ->
      case read_file(path) {
        Ok(image) ->
          Ok(#(mime(path), image, width, height, bit_array.byte_size(image)))
        Error(_) -> Error(crashed)
      }
    _ -> Error("unparseable renderer output")
  }
}

fn first_line(output: BitArray) -> BitArray {
  case binary_split(output, <<"\n">>) {
    [first, ..] -> first
    [] -> output
  }
}

fn mime(path: String) -> String {
  case extension(path) {
    ".jpg" -> "image/jpeg"
    ".webp" -> "image/webp"
    _ -> "image/png"
  }
}

/// Runs `render` with a new scratch directory under `TMPDIR` named from
/// `prefix`, then deletes the directory and everything in it. When the
/// directory cannot be made, or `render` crashes, the result is
/// `Error(crashed)`, and a directory this call did not make is left alone.
pub fn in_scratch(
  prefix: String,
  crashed: e,
  render: fn(String) -> Result(a, e),
) -> Result(a, e) {
  let directory = scratch(prefix)
  case make_dir(directory) == ok() {
    False -> Error(crashed)
    True -> {
      let outcome =
        albedo_protect.attempt(fn() { render(directory) })
        |> result.map_error(fn(_) { crashed })
        |> result.flatten
      let _ = del_dir_r(directory)
      outcome
    }
  }
}

/// unique_integer restarts in every VM. the pid keeps daemons apart
fn scratch(prefix: String) -> String {
  let temporary = option.unwrap(albedo_env.lookup("TMPDIR"), "/tmp")
  join(
    temporary,
    prefix
      <> charlist.to_string(os_pid())
      <> "-"
      <> int.to_string(unique_integer([atom.create("positive")])),
  )
}

/// Makes the directory at `path`. Its parent must exist.
pub fn make_directory(path: String) -> Result(Nil, Nil) {
  case make_dir(path) == ok() {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

/// Writes `text` to a renderer input file, replacing it. A failed write
/// surfaces as the renderer's own error about the missing input.
pub fn write_input(path: String, text: String) -> Nil {
  let _ = write_file(path, text)
  Nil
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// The binary's stdout, with stderr merged in so failures explain
/// themselves. `timeout_ms` bounds each wait for output.
fn run_port(
  executable: String,
  args: List(String),
  timeout_ms: Int,
) -> Result(BitArray, String) {
  let port =
    albedo_ports.open(executable, [
      albedo_ports.Args(args),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
      albedo_ports.Hide,
      albedo_ports.StderrToStdout,
    ])
  case albedo_ports.collect(port, timeout_ms) {
    Ok(#(0, output)) -> Ok(output)
    Ok(#(_, output)) ->
      Error(unchecked_text(<<"renderer failed: ":utf8, output:bits>>))
    Error(Nil) -> Error("the renderer timed out")
  }
}

/// The renderer's report as text. It is not checked: callers have always
/// read the bytes it wrote.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "extension")
fn extension(path: String) -> String

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "binary", "split")
fn binary_split(subject: BitArray, pattern: BitArray) -> List(BitArray)

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Atom)) -> Int

@external(erlang, "os", "getpid")
fn os_pid() -> Charlist

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_bytes(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)
