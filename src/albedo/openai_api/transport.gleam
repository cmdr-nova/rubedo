import gleam/string_tree.{type StringTree}

/// A streaming HTTP connection owned by the process that opened it.
pub type Connection

pub type Error {
  InvalidUrl
  /// Caller-supplied header names or values are invalid; nothing was sent.
  InvalidHeaders
  TransportError(String)
  /// The trusted host's pre-write admission check refused this request.
  RequestRefused(String)
  TimedOut
}

pub type Message {
  Headers(status: Int, headers: List(#(String, String)), final: Bool)
  Data(bytes: BitArray, final: Bool)
}

/// Run with a calling-process-local admission check. The transport captures
/// the check for each request and runs it after acquiring a connected socket,
/// immediately before writing HTTP bytes. Error messages must be safe to show
/// to callers; a raised check becomes a constant refusal message.
///
/// Nested scopes restore the previous check on return or raise. This is a
/// trusted host callback, not a sandbox. Guarded requests may reuse healthy
/// pooled sockets, but never implicitly replay the same prepared request.
@external(erlang, "albedo_openai_transport", "with_request_guard")
pub fn with_request_guard(
  guard: fn() -> Result(Nil, String),
  run: fn() -> value,
) -> value

/// Open a POST request and begin its streaming response.
/// Header names must be nonempty HTTP tokens and values must contain no CR/LF.
/// Invalid headers are refused before socket acquisition. Valid values retain
/// their exact bytes, including caller-supplied signed Host headers.
@external(erlang, "albedo_openai_transport", "open")
pub fn open(
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error)

/// `body` sent zstd-compressed under `content-encoding: zstd`, for a server
/// known to accept that. A body carrying stored images is sent uncompressed.
@external(erlang, "albedo_openai_transport", "zstd")
pub fn zstd(body: StringTree) -> StringTree

/// `body` sent gzip-compressed under `content-encoding: gzip`, as `zstd`.
@external(erlang, "albedo_openai_transport", "gzip")
pub fn gzip(body: StringTree) -> StringTree

/// `open` on a fresh connection that is never pooled or replayed, for a
/// side-effecting request. The socket still belongs to the caller.
@external(erlang, "albedo_openai_transport", "open_once")
pub fn open_once(
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error)

/// `open` with another HTTP method; a GET sends no body.
@external(erlang, "albedo_openai_transport", "open")
pub fn open_method(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error)

/// Wait for the next response headers or body chunk. The open timeout bounds
/// the wait for headers; a body chunk is awaited for as long as the
/// connection is alive, which TCP keepalive checks on the same timeout.
@external(erlang, "albedo_openai_transport", "receive_message")
pub fn receive(connection: Connection) -> Result(Message, Error)

/// `receive`, waiting at most `timeout_ms` for each read instead of the
/// budget the connection was opened with.
@external(erlang, "albedo_openai_transport", "receive_message")
pub fn receive_within(
  connection: Connection,
  timeout_ms: Int,
) -> Result(Message, Error)

/// The ms every provider budget is held to, from ALBEDO_PROVIDER_TIMEOUT_MS,
/// or 0 when it is unset: tests reach a timeout in seconds with it.
@external(erlang, "albedo_openai_transport", "budget_cap")
pub fn budget_cap() -> Int

/// Close the connection, or keep it for the next request to the same host
/// when its whole response was read, and discard its pending messages.
@external(erlang, "albedo_openai_transport", "close")
pub fn close(connection: Connection) -> Nil

/// Run a callback and close the connection whether it returns or raises. A
/// callback that returns Ok keeps the connection for the next request even
/// when the response's last bytes have not been read yet.
@external(erlang, "albedo_openai_transport", "with_connection")
pub fn with_connection(connection: Connection, run: fn() -> value) -> value

/// Like with_connection, but every error or raised callback discards the
/// socket even after HTTP EOF. Protocols that validate a complete response
/// before settling a turn use this to avoid pooling cancelled/invalid output.
@external(erlang, "albedo_openai_transport", "with_connection_discard_errors")
pub fn with_connection_discard_errors(
  connection: Connection,
  run: fn() -> value,
) -> value

/// Receive headers or bytes before an absolute monotonic deadline. Partial
/// HTTP headers/chunk framing cannot restart this budget. Existing relative
/// receive APIs keep their current behavior.
@external(erlang, "albedo_openai_transport", "receive_until")
pub fn receive_until(
  connection: Connection,
  deadline_ms: Int,
) -> Result(Message, Error)
