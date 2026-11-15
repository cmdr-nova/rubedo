-module(albedo_openai_transport).

%% Native bindings for transport.gleam, which owns the request flow, pooling
%% and replay policy, response framing, and connection state. What stays here
%% cannot be written in Gleam, or would be clearly worse there:
%%
%% - Socket calls. gen_tcp, inet, and ssl have no Gleam binding here.
%% - await/3, a receive that matches one socket's messages. A gleam_erlang
%%   selector selects by tag and arity, not by socket.
%% - Response head decoding with erlang:decode_packet.
%% - The request body codec. It walks untyped iodata holding stored-image and
%%   attestation placeholders and their funs, so at most one image payload is
%%   held while the body is written.
%% - Exception handling: the request guard scope's try/after, the request
%%   writer's catch, and with_connection's close before re-raising.

-export([
    destination/2,
    with_request_guard/2,
    request_guard/0,
    protect/1,
    on_raise/2,
    await/3,
    send/3,
    setopts/3,
    close_socket/2,
    controlling_process/3,
    response_head/1,
    compressible/1,
    body/1,
    write_body/3,
    compact/1,
    materialize/1
]).

%% The URL a request goes to, which is URL itself. The offline Antigravity
%% fixture (test/e2e/antigravity_support.py) recompiles this function in a
%% private build to route its requests to a local server.
destination(URL, _Headers) ->
    URL.

%% Only the calling process sees this scope. try/after restores nesting even
%% when Run raises; the request captures its check before acquiring a socket.
with_request_guard(Guard, Run) when is_function(Guard, 0), is_function(Run, 0) ->
    Key = {?MODULE, request_guard},
    Previous = get(Key),
    put(Key, Guard),
    try
        Run()
    after
        case Previous of
            undefined -> erase(Key);
            _ -> put(Key, Previous)
        end
    end.

%% The calling process's current request guard as an option.
request_guard() ->
    case get({?MODULE, request_guard}) of
        undefined -> none;
        Guard -> {some, Guard}
    end.

%% Run's value, or how it raised: an invalid body names its reason, and any
%% other exception is reported without its details.
protect(Run) ->
    try
        {ok, Run()}
    catch
        error:{attested_body, Why} -> {error, {attested_body, Why}};
        _:_ -> {error, crashed}
    end.

%% Runs Run. When it raises, runs Cleanup and raises the same exception.
on_raise(Run, Cleanup) ->
    try
        Run()
    catch
        Class:Reason:Stack ->
            Cleanup(),
            erlang:raise(Class, Reason, Stack)
    end.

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

send(tcp, Socket, Data) -> result(gen_tcp:send(Socket, Data));
send(tls, Socket, Data) -> result(ssl:send(Socket, Data)).

setopts(tcp, Socket, Options) -> result(inet:setopts(Socket, Options));
setopts(tls, Socket, Options) -> result(ssl:setopts(Socket, Options)).

controlling_process(tcp, Socket, Pid) -> result(gen_tcp:controlling_process(Socket, Pid));
controlling_process(tls, Socket, Pid) -> result(ssl:controlling_process(Socket, Pid)).

close_socket(tcp, Socket) ->
    gen_tcp:close(Socket),
    nil;
close_socket(tls, Socket) ->
    _ = ssl:close(Socket),
    nil.

result(ok) -> {ok, nil};
result({error, _} = Error) -> Error.

%% {head, Version, Status, Headers, Rest} with lowercase header names, more
%% when Buffer ends inside the head, or {head_error, Reason}.
response_head(Buffer) ->
    case erlang:decode_packet(http_bin, Buffer, []) of
        {ok, {http_response, Version, Status, _Reason}, Rest} ->
            response_headers(Rest, Version, Status, []);
        {ok, _, _} ->
            {head_error, malformed_status_line};
        {more, _} ->
            more;
        {error, Reason} ->
            {head_error, Reason}
    end.

response_headers(Buffer, Version, Status, Headers) ->
    case erlang:decode_packet(httph_bin, Buffer, []) of
        {ok, {http_header, _, Name, _, Value}, Rest} ->
            response_headers(Rest, Version, Status, [{header_name(Name), Value} | Headers]);
        {ok, http_eoh, Rest} ->
            {head, Version, Status, lists:reverse(Headers), Rest};
        {ok, _, _} ->
            {head_error, malformed_header};
        {more, _} ->
            more;
        {error, Reason} ->
            {head_error, Reason}
    end.

header_name(Name) when is_atom(Name) -> string:lowercase(atom_to_binary(Name));
header_name(Name) -> string:lowercase(Name).

%% Whether a body may be compressed: it holds no stored image and is valid.
compressible(Body) ->
    try segments(Body) of
        plain -> true;
        {Segments, _Length, _Marker} -> not lists:keymember(image, 1, Segments)
    catch
        error:{attested_body, _} -> false
    end.

%% The body's length on the wire and the form write_body/3 sends. Raises
%% error:{attested_body, Why} for a body that breaks a placeholder rule.
body(Body) ->
    case segments(Body) of
        plain -> {iolist_size(Body), {plain, Body}};
        {Segments, Size, Marker} -> {Size, {segments, Segments, hasher(Marker)}}
    end.

%% Segmented body writer for lazy image reads and streaming attestation.
%% Invariants: nothing placeholder-bearing may follow {albedo_attest, ...},
%% and Emit must return exactly byte_size(Placeholder). Each send returns once
%% the socket has taken its segment, so at most one image payload is held at a
%% time. Answers {error, {send_failed, Reason}} or {error, {body_failed, Why}}.
write_body(Transport, Socket, {plain, Body}) ->
    sent(send(Transport, Socket, Body));
write_body(Transport, Socket, {segments, Segments, Hasher}) ->
    write(fun(Data) -> sent(send(Transport, Socket, Data)) end, Segments, Hasher).

sent({ok, nil}) -> {ok, nil};
sent({error, Reason}) -> {error, {send_failed, Reason}}.

write(_, [], _) ->
    {ok, nil};
write(Send, [{data, Data} | Rest], Hasher) ->
    then(Send(Data), fun() -> write(Send, Rest, feed(Hasher, Data)) end);
write(Send, [{image, Size, Read} | Rest], Hasher) ->
    case read_payload(Size, Read) of
        {ok, Payload} -> then(Send(Payload), fun() -> write(Send, Rest, feed(Hasher, Payload)) end);
        {error, Why} -> {error, {body_failed, Why}}
    end;
write(Send, [{attest, _, _} = Segment | Rest], Hasher) ->
    Value = marker_value(Segment, Rest, Hasher),
    then(Send(Value), fun() -> write(Send, Rest, done) end).

then({ok, nil}, Next) -> Next();
then({error, _} = Error, _) -> Error.

%% A plain body as one binary: a retry keeps it off the heap, not as the
%% encoder's many small pieces. Segmented bodies stay as they are.
compact(Body) ->
    try
        iolist_to_binary(Body)
    catch
        error:badarg -> Body
    end.

segments(Body) ->
    case walk(Body, {[], [], 0, none}) of
        {_, _, _, none} ->
            plain;
        {Current, Segments, Length, Marker} ->
            {lists:reverse(flush(Current, Segments)), Length, Marker}
    end.

walk({albedo_image, Size, Read}, {Current, Segments, Length, Marker}) ->
    case Marker of
        {_, _, _, _} ->
            bad_body(<<"a stored image cannot follow an attestation marker">>);
        _ ->
            {[], [{image, Size, Read} | flush(Current, Segments)], Length + Size, images}
    end;
walk({albedo_attest, Init, Update, Emit, Placeholder}, {Current, Segments, Length, Marker}) ->
    case Marker of
        {_, _, _, _} ->
            bad_body(<<"a body may carry at most one attestation marker">>);
        _ ->
            {
                [],
                [{attest, Emit, Placeholder} | flush(Current, Segments)],
                Length + byte_size(Placeholder),
                {Init, Update, Emit, Placeholder}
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

bad_body(Why) -> erlang:error({attested_body, Why}).

flush([], Segments) -> Segments;
flush(Current, Segments) -> [{data, lists:reverse(Current)} | Segments].

hasher(none) -> none;
hasher(images) -> none;
hasher({Init, Update, _Emit, _Placeholder}) -> {hashing, Update, Init()}.

feed(none, _) -> none;
feed(done, _) -> done;
feed({hashing, Update, State}, Data) -> {hashing, Update, Update(State, Data)}.

%% Emits marker digits; walk guarantees only in-memory data segments follow.
marker_value({attest, Emit, Placeholder}, Rest, {hashing, Update, State}) ->
    Tail = [Data || {data, Data} <- Rest],
    Emit(Update(Update(State, Placeholder), Tail)).

read_payload(Size, Read) ->
    case Read() of
        {ok, Payload} when byte_size(Payload) =:= Size -> {ok, Payload};
        _ -> {error, <<"a stored image payload is missing or damaged">>}
    end.

%% The exact binary sent over the wire, with payloads read and markers spliced.
materialize(Body) ->
    try
        case segments(Body) of
            plain -> {ok, iolist_to_binary(Body)};
            {Segments, _Length, Marker} -> fold(Segments, hasher(Marker), [])
        end
    catch
        error:{attested_body, Why} -> {error, Why};
        _:_ -> {error, <<"a body could not be materialized">>}
    end.

fold([], _, Out) ->
    {ok, iolist_to_binary(lists:reverse(Out))};
fold([{data, Data} | Rest], Hasher, Out) ->
    fold(Rest, feed(Hasher, Data), [Data | Out]);
fold([{image, Size, Read} | Rest], Hasher, Out) ->
    case read_payload(Size, Read) of
        {ok, Payload} -> fold(Rest, feed(Hasher, Payload), [Payload | Out]);
        {error, _} = Error -> Error
    end;
fold([{attest, _, _} = Segment | Rest], Hasher, Out) ->
    Value = marker_value(Segment, Rest, Hasher),
    fold(Rest, done, [Value | Out]).
