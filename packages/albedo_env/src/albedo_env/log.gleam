//// Messages for the VM's logger, at warning, error or debug level. The
//// message is logged as given, never as a format string. Never include
//// secrets or tokens.

import gleam/dict.{type Dict}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}

/// Logs `message` at warning level.
pub fn warning(message: String) -> Nil {
  logger_warning("~ts", [message])
  Nil
}

/// Logs `message` at error level.
pub fn error(message: String) -> Nil {
  logger_error("~ts", [message])
  Nil
}

/// Logs `message` at error level, routing the event through `group_leader` so
/// a process started for a remote caller still logs on the local node.
pub fn error_with_group_leader(message: String, group_leader: Pid) -> Nil {
  logger_error_meta(
    "~ts",
    [message],
    dict.from_list([#(atom.create("gl"), group_leader)]),
  )
  Nil
}

/// Logs `message` at debug level.
pub fn debug(message: String) -> Nil {
  logger_debug("~ts", [message])
  Nil
}

@external(erlang, "logger", "warning")
fn logger_warning(format: String, arguments: List(String)) -> a

@external(erlang, "logger", "error")
fn logger_error(format: String, arguments: List(String)) -> a

@external(erlang, "logger", "error")
fn logger_error_meta(
  format: String,
  arguments: List(String),
  metadata: Dict(Atom, Pid),
) -> a

@external(erlang, "logger", "debug")
fn logger_debug(format: String, arguments: List(String)) -> a
