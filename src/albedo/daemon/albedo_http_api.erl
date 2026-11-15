%% Bindings Gleam cannot express without new dependencies: mist's connection
%% record and its glisten socket, which albedo reaches only through mist, and
%% OTP's zstd, whose failures are exceptions. The chunked body parser, the
%% Accept-Encoding policy and the instance id live in daemon/http_api and
%% daemon/http_coding.
-module(albedo_http_api).
-export([
    zstd_compress/1,
    zstd_stream/0,
    zstd_flush/2,
    zstd_end/1,
    zstd_decompress/2,
    stream_socket/1,
    chunked_source/1
]).

%% The window a frame declares is the memory its decoder must hold: a client
%% keeps one decoder open for the life of a session stream, and klauspost's
%% decoder allocates twice the window below 2 MiB. 64 KiB keeps a client's
%% stream decoder near 200 KiB (down from 1.2 MiB at level 1's 512 KiB) and
%% costs about 2% more bytes on a real session stream.
-define(zstd_window_log, 16).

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

%% The bytes mist buffered past the request head, and a reader for more from
%% the same socket, for a body mist has not started reading.
chunked_source({connection, {initial, Buffered}, Socket, Transport, _}) ->
    Receive = fun(Amount, Timeout) ->
        'glisten@transport':receive_timeout(Transport, Socket, Amount, Timeout)
    end,
    {ok, {Buffered, Receive}};
chunked_source(_) ->
    {error, nil}.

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
