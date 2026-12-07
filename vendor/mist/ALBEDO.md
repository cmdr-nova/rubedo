# mist 6.0.3, patched for albedo

Hex mist 6.0.3 with seven changes.

The first, in `src/mist/internal/handler.gleam` and
`src/mist/internal/http/handler.gleam`: the idle close mist arms after each
response (10 s) is also armed when a connection opens, and the first packet
cancels it as before. Stock mist keeps a connection that never sends a request
open for as long as the client does, so idle or abandoned clients pin file
descriptors, and a daemon that ran out of files could not get them back
(`an_idle_connection_is_closed_test_` in
`apps/albedo/test/albedo/http/listener_test.gleam`).

The second, in `src/mist/internal/clock.gleam`: the date clock that mist's
application starts at boot allows its initialiser 60 s instead of 500 ms. The
initialiser only creates an ETS table and sends a message, but on a cold VM it
also loads modules from disk. A disk that stalls for more than half a second
then failed the `mist` application, and with it the daemon's or `gleam test`'s
whole boot (`{init_timeout, {mist@internal@clock, start, ...}}`).

The third, in `src/mist.gleam` and the same two handlers: the idle time, 10 s
as before, is a builder option, `mist.idle_timeout(builder, ms)`, kept in each
HTTP/1 connection's state. The daemon keeps the default; the listener test sets
200 ms so it does not wait 10 s for a close.

The fourth, in `src/mist.gleam`, enables socket notifications for SSE and exits
the response actor when its client disconnects.

The fifth, in `src/mist/internal/http.gleam`: `upgrade_socket` upgrades only an
RFC 6455 opening handshake (section 4.2.1), a GET whose `Upgrade` is
`websocket` and whose `Connection` lists `Upgrade` (both without case), with
`Sec-WebSocket-Version: 13` and a key that is base64 of 16 bytes. Anything else
gets mist's empty 400. Stock mist upgraded any request that named the
`Upgrade`, key and version headers, whatever they held
(`a_websocket_handshake_with_another_version_is_refused_test_` in
`apps/albedo/test/albedo/http/listener_test.gleam`).

The sixth, in the same file's `parse_headers`: a request's repeated field lines
combine in order, separated by commas (RFC 9110 section 5.3). Stock mist kept
only the last line, so a request with a foreign and an allowed `Origin` reached
the daemon as the allowed one
(`repeated_field_lines_reach_the_handler_combined_test_`). A combined `Host`
is refused with a 400 like a missing one (RFC 9112 section 3.2), and two
`Content-Length` lines reach the daemon as a list it refuses as ambiguous
framing instead of a body read at the last line's length
(`repeated_length_and_host_lines_are_refused_test_`).

The seventh, in `src/mist/internal/http/handler.gleam`: a response to a request
whose `Connection` field lists `close` (without case) says
`Connection: close`, and mist closes the connection after it (RFC 9112 section
9.6). Stock mist kept it open until the idle close
(`a_request_that_says_close_closes_the_connection_test_`).

The generated `.erl` and `include/` files from the Hex tarball are dropped;
gleam builds this copy from source. To move to a newer mist, copy its Hex
package here the same way and reapply the marked hunks (search `albedo:`),
or drop this directory once upstream closes connections that never send a
request.
