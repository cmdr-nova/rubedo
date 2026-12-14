//// Why a configured MCP server did not connect, as the extension that runs
//// MCP servers reports it: to a session in its warning, and to the daemon's
//// settings when a save checks the server's connection.

/// What stopped a server from opening.
pub type Kind {
  /// Its definition cannot start on the daemon's host: a command that is not
  /// on PATH, or an environment variable that is not set.
  Unstartable
  /// No connection: the name did not resolve, the connection was refused or
  /// broke, the TLS handshake failed, or the server exited first.
  Unreachable
  /// It did not answer within its startup or call timeout.
  TimedOut
  /// It answered with an HTTP error status or a JSON-RPC error.
  Refused
  /// It answered with something that is not MCP.
  Malformed
  /// It speaks no protocol version albedo speaks.
  Incompatible
}

/// A failure and the reason a user is shown. The reason is one line of at
/// most 256 scalars and holds no secret the server was given.
pub type Failure {
  Failure(kind: Kind, reason: String)
}
