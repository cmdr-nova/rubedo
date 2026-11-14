-module(albedo_http_api).
-export([
    accepts_zstd/1,
    zstd_compress/1,
    zstd_stream/0,
    zstd_flush/2,
    zstd_end/1,
    zstd_decompress/2,
    stream_socket/1,
    instance_id/0,
    read_chunked/2
]).

%% The window a frame declares is the memory its decoder must hold: a client
%% keeps one decoder open for the life of a session stream, and klauspost's
%% decoder allocates twice the window below 2 MiB. 64 KiB keeps a client's
%% stream decoder near 200 KiB (down from 1.2 MiB at level 1's 512 KiB) and
%% costs about 2% more bytes on a real session stream.
-define(zstd_window_log, 16).

%% The listener captures this identity once at daemon startup.
instance_id() ->
    Bytes = crypto:strong_rand_bytes(16),
    binary:encode_hex(Bytes, lowercase).

%% A stalled reader can occupy only its own stream owner, for at most one
%% second per write. The subscriber's owner death releases its bounded queue.
stream_socket({connection, _, Socket, Transport, _}) ->
    Options = [{send_timeout, 1000}, {send_timeout_close, true}],
    Result =
        case Transport of
            tcp -> inet:setopts(Socket, Options);
            ssl -> ssl:setopts(Socket, Options)
        end,
    case Result of
        ok -> {ok, nil};
        _ -> {error, <<"socket unavailable">>}
    end.

%% Mist 6's whole-body chunked reader does not enforce its byte limit. Decode
%% framing here so an oversized chunk is refused before reading its payload.
read_chunked({connection, {initial, Buffered}, Socket, Transport, _}, Limit) ->
    try
        Deadline = erlang:monotonic_time(millisecond) + 15000,
        {Bytes, <<>>} = chunks(Socket, Transport, Buffered, Limit, [], Deadline),
        {ok, Bytes}
    catch
        throw:too_large -> {error, excess_body};
        _:_ -> {error, malformed_body}
    end;
read_chunked(_, _) ->
    {error, malformed_body}.

chunks(Socket, Transport, Buffered, Remaining, Pieces, Deadline) ->
    {Line, Rest} = line(Socket, Transport, Buffered, 8192, Deadline),
    [Digits | _] = binary:split(Line, <<";">>, [global]),
    true = byte_size(Digits) > 0 andalso byte_size(Digits) =< 16,
    true = re:run(Digits, <<"^[0-9A-Fa-f]+$">>, [{capture, none}]) =:= match,
    Size = binary_to_integer(Digits, 16),
    case Size of
        0 ->
            Trailing = trailers(Socket, Transport, Rest, 8192, Deadline),
            {iolist_to_binary(lists:reverse(Pieces)), Trailing};
        _ when Size > Remaining -> throw(too_large);
        _ ->
            {Payload, Buffered1} = exact(Socket, Transport, Rest, Size, Deadline),
            {<<13, 10>>, Buffered2} = exact(Socket, Transport, Buffered1, 2, Deadline),
            chunks(Socket, Transport, Buffered2, Remaining - Size, [Payload | Pieces], Deadline)
    end.

trailers(Socket, Transport, Buffered, Remaining, Deadline) ->
    {Line, Rest} = line(Socket, Transport, Buffered, Remaining, Deadline),
    case Line of
        <<>> ->
            Rest;
        _ ->
            [Name, _Value] = binary:split(Line, <<":">>),
            true = re:run(Name, <<"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$">>, [{capture, none}]) =:= match,
            false = lists:member(string:lowercase(Name), [
                <<"authorization">>,
                <<"content-length">>,
                <<"transfer-encoding">>,
                <<"content-type">>,
                <<"origin">>,
                <<"host">>
            ]),
            trailers(Socket, Transport, Rest, Remaining - byte_size(Line) - 2, Deadline)
    end.

line(Socket, Transport, Buffered, Limit, Deadline) when Limit > 0 ->
    case binary:match(Buffered, <<13, 10>>) of
        {At, 2} when At =< Limit ->
            <<Line:At/binary, 13, 10, Rest/binary>> = Buffered,
            {Line, Rest};
        nomatch when byte_size(Buffered) < Limit ->
            More = receive_bytes(Socket, Transport, 1, Deadline),
            line(Socket, Transport, <<Buffered/binary, More/binary>>, Limit, Deadline);
        _ ->
            erlang:error(invalid_chunk_header)
    end;
line(_, _, _, _, _) ->
    erlang:error(invalid_chunk_header).

exact(_, _, Buffered, Size, _) when byte_size(Buffered) >= Size ->
    <<Value:Size/binary, Rest/binary>> = Buffered,
    {Value, Rest};
exact(Socket, Transport, Buffered, Size, Deadline) ->
    More = receive_bytes(Socket, Transport, Size - byte_size(Buffered), Deadline),
    exact(Socket, Transport, <<Buffered/binary, More/binary>>, Size, Deadline).

receive_bytes(Socket, Transport, Amount, Deadline) ->
    Timeout = Deadline - erlang:monotonic_time(millisecond),
    true = Timeout > 0,
    {ok, Bytes} = 'glisten@transport':receive_timeout(Transport, Socket, Amount, Timeout),
    true = byte_size(Bytes) > 0,
    Bytes.

%% Whether an Accept-Encoding header admits zstd, by name or wildcard.
accepts_zstd(Header) ->
    try
        true = byte_size(Header) =< 8192,
        Codings = [
            coding(Part)
         || Part0 <- binary:split(Header, <<",">>, [global]),
            Part <- [string:trim(Part0)],
            Part =/= <<>>
        ],
        Named = [Quality || {<<"zstd">>, Quality} <- Codings],
        Any = [Quality || {<<"*">>, Quality} <- Codings],
        Quality =
            case {Named, Any} of
                {[_ | _], _} -> lists:max(Named);
                {[], [_ | _]} -> lists:max(Any);
                {[], []} -> 0
            end,
        Quality > 0
    catch
        _:_ -> false
    end.

coding(Part) ->
    {ok, Coding} = 'albedo@harness@sdk@http_api':media_range(Part),
    Coding.

zstd_compress(Data) -> zstd:compress(Data, zstd_params()).

zstd_stream() ->
    {ok, Context} = zstd:context(compress, zstd_params()),
    Context.

zstd_params() -> #{compressionLevel => 1, windowLog => ?zstd_window_log}.

%% Everything written so far, decodable by a reader without waiting for more.
zstd_flush(Context, Data) ->
    Buffered = zstd_feed(Context, Data),
    {continue, Flushed} = zstd:flush(Context),
    [Buffered, Flushed].

zstd_feed(Context, Data) ->
    case zstd:stream(Context, Data) of
        {continue, Rest, Out} -> [Out | zstd_feed(Context, Rest)];
        {continue, Out} -> [Out]
    end.

zstd_end(Context) ->
    {done, Tail} = zstd:finish(Context, <<>>),
    Tail.

%% One frame that declares its decoded size, at most Limit bytes. Output is
%% produced in bounded steps, so a frame that lies about its size cannot
%% allocate past Limit, and a truncated frame fails the size check.
zstd_decompress(Data, Limit) ->
    try
        {ok, #{frameContentSize := Size}} = zstd:get_frame_header(Data),
        true = is_integer(Size) andalso Size =< Limit,
        {ok, Context} = zstd:context(decompress),
        try
            inflate(Context, Data, Size, [], 0)
        after
            zstd:close(Context)
        end
    catch
        _:_ -> {error, nil}
    end.

inflate(_, _, Size, _, Total) when Total > Size -> {error, nil};
inflate(Context, Data, Size, Acc, Total) ->
    case zstd:stream(Context, Data) of
        {continue, Rest, Out} ->
            inflate(Context, Rest, Size, [Out | Acc], Total + byte_size(Out));
        {continue, Out} when Total + byte_size(Out) =:= Size ->
            {ok, iolist_to_binary(lists:reverse(Acc, [Out]))};
        {continue, _} ->
            {error, nil}
    end.
