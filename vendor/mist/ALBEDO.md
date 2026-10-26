# mist 6.0.3, patched for albedo

Hex mist 6.0.3 with one change, in `src/mist/internal/handler.gleam` and
`src/mist/internal/http/handler.gleam`: the idle close mist arms after each
response (10 s) is also armed when a connection opens, and the first packet
cancels it as before. Stock mist keeps a connection that never sends a request
open for as long as the client does, so idle or abandoned clients pin file
descriptors, and a daemon that ran out of files could not get them back
(`test/e2e/daemon_test.py`, `test_a_connection_that_never_sends_a_request_is_closed`).

The generated `.erl` and `include/` files from the Hex tarball are dropped;
gleam builds this copy from source. To move to a newer mist, copy its Hex
package here the same way and reapply the two marked hunks (search `albedo:`),
or drop this directory once upstream closes connections that never send a
request.
