-module(albedo_openai_transport).

%% Native bindings for the streaming transport. transport.gleam owns the
%% request flow, pooling and replay policy, response framing, and connection
%% state; request_body.gleam owns the body plan and its streaming write. What
%% stays here cannot be written in Gleam, or would be clearly worse there:
%%
%% - await/3, a receive that matches one socket's messages. A socket's
%%   messages carry the socket in their second element, and a gleam_erlang
%%   selector selects by the first element and arity only.
%% - segments/1, which walks untyped iodata holding stored-image and
%%   attestation placeholders, telling binaries, byte integers, nested lists
%%   and the placeholders apart with guards on every request's body.

-export([await/3, segments/1]).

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

%% request_body.Plan: {ok, plain} for a body without placeholders, or
%% {ok, {segmented, Segments, Length, Marker}} with its in-memory data runs,
%% {image, Size, Read} and {attest, Emit, Placeholder} segments in order, its
%% length on the wire, and no_marker, images or
%% {attestation, Init, Update, Emit, Placeholder}. A body that breaks a
%% placeholder rule answers {error, Why}.
segments(Body) ->
    try walk(Body, {[], [], 0, no_marker}) of
        {_, _, _, no_marker} ->
            {ok, plain};
        {Current, Segments, Length, Marker} ->
            {ok, {segmented, lists:reverse(flush(Current, Segments)), Length, Marker}}
    catch
        throw:{attested_body, Why} -> {error, Why}
    end.

walk({albedo_image, Size, Read}, {Current, Segments, Length, Marker}) ->
    case Marker of
        {attestation, _, _, _, _} ->
            bad_body(<<"a stored image cannot follow an attestation marker">>);
        _ ->
            {[], [{image, Size, Read} | flush(Current, Segments)], Length + Size, images}
    end;
walk({albedo_attest, Init, Update, Emit, Placeholder}, {Current, Segments, Length, Marker}) ->
    case Marker of
        {attestation, _, _, _, _} ->
            bad_body(<<"a body may carry at most one attestation marker">>);
        _ ->
            {
                [],
                [{attest, Emit, Placeholder} | flush(Current, Segments)],
                Length + byte_size(Placeholder),
                {attestation, Init, Update, Emit, Placeholder}
            }
    end;
walk([H | T], Acc) ->
    walk(T, walk(H, Acc));
walk([], Acc) ->
    Acc;
walk(Piece, {Current, Segments, Length, Marker}) when is_binary(Piece) ->
    {[Piece | Current], Segments, Length + byte_size(Piece), Marker};
walk(Byte, {Current, Segments, Length, Marker}) when is_integer(Byte) ->
    {[Byte | Current], Segments, Length + 1, Marker}.

bad_body(Why) -> throw({attested_body, Why}).

flush([], Segments) -> Segments;
flush(Current, Segments) -> [{data, lists:reverse(Current)} | Segments].
