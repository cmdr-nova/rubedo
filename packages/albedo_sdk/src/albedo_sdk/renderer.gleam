//// The optional `albedo-render` binary built from `native/render`. It runs
//// as a subprocess, so a crash is an error, never a daemon loss. Give each
//// render its own scratch directory with `in_scratch`, so concurrent renders
//// cannot collide. Snapcompact renders frames through it, and requests fit
//// oversized images with `fit`.

import albedo_bytes
import albedo_clock
import albedo_env
import albedo_file
import albedo_ports
import albedo_ports/subprocess
import albedo_protect
import albedo_sdk/priv
import gleam/bit_array
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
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
    Ok(directory) -> albedo_file.join(directory, "bin/albedo-render")
    Error(Nil) -> ""
  }
  case albedo_file.is_file(built) {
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
  let input = albedo_file.join(scratch, "in")
  use Nil <- result.try(
    albedo_file.write(input, bytes) |> result.replace_error(crashed),
  )
  let args =
    list.append(
      ["--fit", int.to_string(edge), input, "--out", scratch],
      extra_flags,
    )
  use output <- result.try(run(args))
  case parse_line(first_line(output)) {
    Image(path:, width:, height:) ->
      case albedo_file.read(path) {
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
  case albedo_file.extension(path) {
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
  case albedo_file.make_directory(directory) {
    Error(_) -> Error(crashed)
    Ok(Nil) -> {
      let outcome =
        albedo_protect.attempt(fn() { render(directory) })
        |> result.replace_error(crashed)
        |> result.flatten
      let _deleted = albedo_file.delete_tree(directory)
      outcome
    }
  }
}

/// unique_integer restarts in every VM. the pid keeps daemons apart
fn scratch(prefix: String) -> String {
  let temporary = option.unwrap(albedo_env.lookup("TMPDIR"), "/tmp")
  albedo_file.join(
    temporary,
    prefix
      <> charlist.to_string(os_pid())
      <> "-"
      <> int.to_string(unique_integer([atom.create("positive")])),
  )
}

/// Makes the directory at `path`. Its parent must exist.
pub fn make_directory(path: String) -> Result(Nil, Nil) {
  albedo_file.make_directory(path) |> result.replace_error(Nil)
}

/// Writes `text` to a renderer input file, replacing it.
pub fn write_input(path: String, text: String) -> Result(Nil, Nil) {
  albedo_file.write(path, bit_array.from_string(text))
  |> result.replace_error(Nil)
}

/// How much of a failed renderer's output its error quotes. A document the
/// renderer rejects may be echoed back at any size.
const failure_bytes = 2048

/// How much output a render may report: one short line per frame. The rest
/// is read and dropped, and a successful render past it is an error, since
/// its report would be cut.
const output_bytes = 4_194_304

/// The binary's stdout, with stderr merged in so failures explain
/// themselves. `timeout_ms` bounds the whole run, not each wait for output.
@internal
pub fn run_port(
  executable: String,
  args: List(String),
  timeout_ms: Int,
) -> Result(BitArray, String) {
  case collect(executable, args, output_bytes, timeout_ms) {
    Finished(0, output, False) -> Ok(output)
    Finished(0, _, True) ->
      Error(
        "renderer output exceeds " <> int.to_string(output_bytes) <> " bytes",
      )
    Finished(_, output, _) ->
      Error(
        "renderer failed: "
        <> albedo_bytes.utf8_lossy_prefix(output, failure_bytes),
      )
    Unfinished -> Error("the renderer timed out")
  }
}

/// How a collected run ended.
@internal
pub type Collected {
  /// The program exited with `status`. `kept` is the start of its output, at
  /// most the budget, and `overflowed` says whether more was dropped.
  Finished(status: Int, kept: BitArray, overflowed: Bool)
  /// The program was still running at the deadline and was killed.
  Unfinished
}

/// Runs `executable` with stderr merged into stdout, keeping at most
/// `budget` bytes of its output and dropping the rest as it arrives, and
/// kills it when it has not exited `timeout_ms` from now.
@internal
pub fn collect(
  executable: String,
  args: List(String),
  budget: Int,
  timeout_ms: Int,
) -> Collected {
  let port =
    albedo_ports.open(executable, [
      albedo_ports.Args(args),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
      albedo_ports.Hide,
      albedo_ports.StderrToStdout,
    ])
  collect_port(port, budget, albedo_clock.monotonic_ms() + timeout_ms)
}

/// `collect` from `port`, which this process owns, until the monotonic time
/// `deadline`. The clock is read before each message: a message already
/// queued when the deadline passes is not taken, so output that arrives
/// faster than it is read cannot carry the run past its deadline.
@internal
pub fn collect_port(port: Port, budget: Int, deadline: Int) -> Collected {
  collect_loop(port, deadline, Kept([], 0, int.max(budget, 0), False))
}

/// The start of a program's output: `parts`, newest first, holding `size`
/// bytes of at most `budget`, and whether more was dropped.
@internal
pub type Kept {
  Kept(parts: List(BitArray), size: Int, budget: Int, overflowed: Bool)
}

/// `kept` with as much of `data` as fits its budget. Once the budget is
/// full, `data` is dropped without adding a part.
@internal
pub fn keep(kept: Kept, data: BitArray) -> Kept {
  let room = kept.budget - kept.size
  let length = bit_array.byte_size(data)
  case length <= room, room > 0 {
    _, _ if length == 0 -> kept
    True, _ ->
      Kept(..kept, parts: [data, ..kept.parts], size: kept.size + length)
    False, True ->
      case bit_array.slice(data, 0, room) {
        Ok(part) ->
          Kept(
            ..kept,
            parts: [part, ..kept.parts],
            size: kept.budget,
            overflowed: True,
          )
        Error(Nil) -> Kept(..kept, overflowed: True)
      }
    False, False -> Kept(..kept, overflowed: True)
  }
}

fn collect_loop(port: Port, deadline: Int, kept: Kept) -> Collected {
  let remaining = deadline - albedo_clock.monotonic_ms()
  let next = case remaining > 0 {
    True -> albedo_ports.next(port, remaining)
    False -> Error(Nil)
  }
  case next {
    Ok(albedo_ports.Data(data)) ->
      collect_loop(port, deadline, keep(kept, data))
    Ok(albedo_ports.Exited(status)) ->
      Finished(
        status,
        bit_array.concat(list.reverse(kept.parts)),
        kept.overflowed,
      )
    Ok(_) -> collect_loop(port, deadline, kept)
    Error(Nil) -> {
      albedo_ports.kill(port)
      Unfinished
    }
  }
}

@external(erlang, "binary", "split")
fn binary_split(subject: BitArray, pattern: BitArray) -> List(BitArray)

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Atom)) -> Int

@external(erlang, "os", "getpid")
fn os_pid() -> Charlist
