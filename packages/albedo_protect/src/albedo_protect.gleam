//// Runs a callback in the calling process and answers its crash as a value,
//// so code that runs other code, such as a plugin host, loses only the call
//// that raised and nothing around it.
////
//// The catches live in `albedo_protect_ffi.erl`, because Gleam has no try.
//// This module owns what a caller sees of a crash.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}

/// An exception `rescue` caught, with what `raise` needs to raise it again.
pub type Crash {
  Crash(class: Atom, reason: Dynamic, stack: Dynamic)
}

/// `run`'s result, with a crash reported as an error like any other failure.
pub fn guarded(run: fn() -> Result(a, String)) -> Result(a, String) {
  case attempt(run) {
    Ok(result) -> result
    Error(crash) -> Error("crashed, " <> crash)
  }
}

/// `run`'s value, or how it crashed.
@external(erlang, "albedo_protect_ffi", "run")
pub fn attempt(run: fn() -> a) -> Result(a, String)

/// `run`'s value, or the exception it raised.
@external(erlang, "albedo_protect_ffi", "rescue")
pub fn rescue(run: fn() -> a) -> Result(a, Crash)

/// `run()`, then `after()` however `run` ends. An exception from `run` is
/// raised again with its original stack once `after` returns.
@external(erlang, "albedo_protect_ffi", "finally")
pub fn finally(run run: fn() -> a, after after: fn() -> b) -> a

/// Raises `crash` again, unchanged.
pub fn raise(crash: Crash) -> a {
  erlang_raise(crash.class, crash.reason, crash.stack)
}

/// The exception as `io_lib` prints it with `~p`, without its class.
pub fn describe(reason: Dynamic) -> String {
  characters_to_binary(format(charlist_p(), [reason]))
}

@external(erlang, "erlang", "raise")
fn erlang_raise(class: Atom, reason: Dynamic, stack: Dynamic) -> a

@external(erlang, "io_lib", "format")
fn format(format: Dynamic, arguments: List(Dynamic)) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(data: Dynamic) -> String

fn charlist_p() -> Dynamic {
  binary_to_list("~p")
}

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Dynamic
