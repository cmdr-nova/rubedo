//// Messages for the VM's logger, at warning, error, or debug level. Wraps
//// `albedo_env/log` so extensions and SDK modules share one logging path
//// without depending on `albedo_env` directly. The message is logged as given,
//// never as a format string. Never include secrets or tokens.

import albedo_env/log

/// Logs `message` at warning level.
pub fn warning(message: String) -> Nil {
  log.warning(message)
}

/// Logs `message` at error level.
pub fn error(message: String) -> Nil {
  log.error(message)
}

/// Logs `message` at debug level.
pub fn debug(message: String) -> Nil {
  log.debug(message)
}
