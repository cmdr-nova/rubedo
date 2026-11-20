-module(albedo_stream_http_fixture).

%% A loopback server for stream_http's own budgets: it answers one request
%% with an event stream that sends only SSE comments, every 50 ms, until the
%% client hangs up. `start(silent)` reads the request and never answers it.
-export([start/0, start/1, url/1, stop/1]).

start() ->
    start(pings).

start(Mode) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, {_Address, Port}} = inet:sockname(Listen),
    Pid = spawn(fun() -> serve(Mode, Listen) end),
    ok = gen_tcp:controlling_process(Listen, Pid),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/v1/responses", [Port])),
    {fixture, Pid, URL}.

url({fixture, _Pid, URL}) -> URL.

stop({fixture, Pid, _URL}) ->
    exit(Pid, shutdown),
    nil.

serve(silent, Listen) ->
    {ok, Socket} = gen_tcp:accept(Listen, 10000),
    gen_tcp:close(Listen),
    ok = read_head(Socket, <<>>),
    receive
        stop -> gen_tcp:close(Socket)
    end;
serve(pings, Listen) ->
    {ok, Socket} = gen_tcp:accept(Listen, 10000),
    gen_tcp:close(Listen),
    ok = read_head(Socket, <<>>),
    ok = gen_tcp:send(Socket, <<
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n"
        "transfer-encoding: chunked\r\n\r\n"
    >>),
    ping(Socket).

%% The request's head; the requests sent here have empty bodies.
read_head(Socket, Read) ->
    case binary:match(Read, <<"\r\n\r\n">>) of
        {_, _} ->
            ok;
        nomatch ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 10000),
            read_head(Socket, <<Read/binary, Bytes/binary>>)
    end.

ping(Socket) ->
    case gen_tcp:send(Socket, <<"8\r\n: ping\n\n\r\n">>) of
        ok ->
            receive
            after 50 -> ping(Socket)
            end;
        {error, _} ->
            gen_tcp:close(Socket)
    end.
