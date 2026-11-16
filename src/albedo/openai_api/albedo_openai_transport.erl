-module(albedo_openai_transport).

%% Native bindings for the streaming transport. transport.gleam owns the
%% request flow, pooling and replay policy, response framing, and connection
%% state; request_body.gleam owns the body plan and its streaming write. What
%% stays here cannot be written in Gleam, or would be clearly worse there:
%%
%% - await/3, a receive that matches one socket's messages. A socket's
%%   messages carry the socket in their second element, and a gleam_erlang
%%   selector selects by the first element and arity only.
%% - piece/1, which tells one term of untyped iodata apart with guards:
%%   a binary, a byte, list structure, or a deferred or digest part.
%%   request_body.gleam walks the body and applies the rules.

-export([await/3, piece/1]).

%% The next message Socket sent its owner, waiting at most Wait ms ({some, N})
%% or forever (none).
await(Transport, Socket, Wait) ->
    {Data, Passive, Closed, Error} = tags(Transport),
    Timeout =
        case Wait of
            none -> infinity;
            {some, Ms} -> Ms
        end,
    receive
        {Data, Socket, Bytes} -> {bytes, Bytes};
        {Passive, Socket} -> passive;
        {Closed, Socket} -> closed;
        {Error, Socket, Reason} -> {socket_error, Reason}
    after Timeout -> timeout
    end.

tags(tcp) -> {tcp, tcp_passive, tcp_closed, tcp_error};
tags(tls) -> {ssl, ssl_passive, ssl_closed, ssl_error}.

%% One piece of an iodata body as request_body.Piece: {bytes, Term, Size}
%% for a binary or a byte, {cons, Head, Tail} and empty for the (possibly
%% improper) list structure, and {part_piece, Part} for a deferred or digest
%% part, request_body.Part's own tuples, which request_body.gleam places in
%% its plan.
piece(Piece) when is_binary(Piece) -> {bytes, Piece, byte_size(Piece)};
piece(Byte) when is_integer(Byte) -> {bytes, Byte, 1};
piece([Head | Tail]) ->
    {cons, Head, Tail};
piece([]) ->
    empty;
piece({albedo_http_deferred, _Size, _Read} = Part) ->
    {part_piece, Part};
piece({albedo_http_digest, _Init, _Update, _Emit, _Placeholder} = Part) ->
    {part_piece, Part}.
