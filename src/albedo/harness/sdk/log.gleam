//// Messages for the daemon's log. Never include secrets or tokens.

/// Logs `message` at warning level.
pub fn warning(message: String) -> Nil {
  logger_warning("~ts", [message])
  Nil
}

/// Logs `message` at debug level.
pub fn debug(message: String) -> Nil {
  logger_debug("~ts", [message])
  Nil
}

@external(erlang, "logger", "warning")
fn logger_warning(format: String, arguments: List(String)) -> a

@external(erlang, "logger", "debug")
fn logger_debug(format: String, arguments: List(String)) -> a
