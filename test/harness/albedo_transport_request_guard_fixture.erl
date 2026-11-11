-module(albedo_transport_request_guard_fixture).
-export([
    start/1,
    url/1,
    stop/1,
    connected/2,
    closed/2,
    stats/1,
    record/1,
    events/0,
    raise_guard/0,
    caught/1,
    isolated/1,
    close_client_socket/1,
    requested/2
]).

%% A disposable loopback peer counts complete requests and all received bytes.
%% Accept, guard admission, and close are synchronized by messages, not sleeps.
start(Mode) ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {packet, raw},
        {reuseaddr, true}
    ]),
    {ok, {{127, 0, 0, 1}, Port}} = inet:sockname(Listen),
    Server = spawn(fun() ->
        process_flag(trap_exit, true),
        server(#{connections => 0, requests => 0, bytes => 0, closed => 0}, [])
    end),
    Acceptor = spawn(fun() -> accept(Listen, Server, Mode, 1) end),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/guard", [Port])),
    {fixture, Server, Acceptor, Listen, Port, URL}.

url({fixture, _, _, _, _, URL}) -> URL.
stop({fixture, Server, Acceptor, Listen, _, _}) ->
    exit(Acceptor, shutdown),
    gen_tcp:close(Listen),
    rpc(Server, stop),
    nil.
connected({fixture, Server, _, _, _, _}, N) -> rpc(Server, {connected, N}).
closed({fixture, Server, _, _, _, _}, N) -> rpc(Server, {closed, N}).
requested({fixture, Server, _, _, _, _}, N) -> rpc(Server, {requested, N}).
stats({fixture, Server, _, _, _, _}) -> rpc(Server, stats).
rpc(Server, Request) ->
    Ref = make_ref(),
    Server ! {call, self(), Ref, Request},
    receive
        {Ref, Reply} -> Reply
    after 3000 -> error(guard_fixture_timeout)
    end.

accept(Listen, Server, Mode, N) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Handler = spawn(fun() ->
                receive
                    {socket, S} -> request(S, Server, Mode, N, 1, <<>>)
                end
            end),
            ok = gen_tcp:controlling_process(Socket, Handler),
            Server ! {connected, Handler},
            Handler ! {socket, Socket},
            accept(Listen, Server, Mode, N + 1);
        _ ->
            ok
    end.

server(Stats, Waiting) ->
    receive
        {connected, Handler} ->
            link(Handler),
            notify(Stats#{connections := maps:get(connections, Stats) + 1}, Waiting);
        {bytes, Count} ->
            notify(Stats#{bytes := maps:get(bytes, Stats) + Count}, Waiting);
        request ->
            notify(Stats#{requests := maps:get(requests, Stats) + 1}, Waiting);
        closed ->
            notify(Stats#{closed := maps:get(closed, Stats) + 1}, Waiting);
        {'EXIT', _, _} ->
            server(Stats, Waiting);
        {call, From, Ref, stats} ->
            From !
                {Ref, {
                    maps:get(connections, Stats), maps:get(requests, Stats), maps:get(bytes, Stats)
                }},
            server(Stats, Waiting);
        {call, From, Ref, stop} ->
            From ! {Ref, nil},
            exit(shutdown);
        {call, From, Ref, {Kind, N}} ->
            notify(Stats, [{From, Ref, Kind, N} | Waiting])
    end.
notify(Stats, Waiting) ->
    Rest = lists:filter(
        fun({From, Ref, Kind, N}) ->
            Key =
                case Kind of
                    connected -> connections;
                    closed -> closed;
                    requested -> requests
                end,
            case maps:get(Key, Stats) >= N of
                true ->
                    From ! {Ref, true},
                    false;
                false ->
                    true
            end
        end,
        Waiting
    ),
    server(Stats, Rest).

request(Socket, Server, Mode, Conn, Number, Buffer) ->
    case complete(Buffer) of
        {ok, Rest} ->
            Server ! request,
            case {Mode, Conn, Number} of
                {drop_second, 1, 2} ->
                    close(Socket, Server);
                _ ->
                    ok = gen_tcp:send(
                        Socket,
                        <<"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok">>
                    ),
                    request(Socket, Server, Mode, Conn, Number + 1, Rest)
            end;
        more ->
            case gen_tcp:recv(Socket, 0, 3000) of
                {ok, Bytes} ->
                    Server ! {bytes, byte_size(Bytes)},
                    request(
                        Socket,
                        Server,
                        Mode,
                        Conn,
                        Number,
                        <<Buffer/binary, Bytes/binary>>
                    );
                _ ->
                    close(Socket, Server)
            end
    end.
complete(Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        {End, 4} ->
            <<Head:End/binary, _:4/binary, Body/binary>> = Buffer,
            Lines = binary:split(Head, <<"\r\n">>, [global]),
            [Length] = [
                binary_to_integer(string:trim(Value))
             || Line <- Lines,
                [Name, Value] <- [binary:split(Line, <<":">>)],
                string:lowercase(Name) =:= <<"content-length">>
            ],
            case Body of
                <<_:Length/binary, Rest/binary>> -> {ok, Rest};
                _ -> more
            end;
        nomatch ->
            more
    end.
close(Socket, Server) ->
    gen_tcp:close(Socket),
    Server ! closed.

record(Event) ->
    put({?MODULE, events}, [
        Event
        | case get({?MODULE, events}) of
            undefined -> [];
            Previous -> Previous
        end
    ]),
    nil.
events() ->
    case erase({?MODULE, events}) of
        undefined -> [];
        Recorded -> lists:reverse(Recorded)
    end.
raise_guard() -> erlang:error(<<"secret exception detail">>).
caught(Run) ->
    try
        Run(),
        false
    catch
        _:_ -> true
    end.
isolated(Run) ->
    Parent = self(),
    Ref = make_ref(),
    spawn(fun() -> Parent ! {Ref, Run()} end),
    receive
        {Ref, Result} -> Result
    after 3000 -> error(guard_fixture_timeout)
    end.

%% Force a send failure after a healthy pooled socket has been acquired.
%% The trusted guard can affect its own socket; this does not fake transport.
close_client_socket({fixture, _, _, _, Port, _}) ->
    [Socket] = [
        S
     || S <- erlang:ports(),
        erlang:port_info(S, connected) =:= {connected, self()},
        peername(S) =:= {ok, {{127, 0, 0, 1}, Port}}
    ],
    ok = gen_tcp:close(Socket),
    {ok, nil}.
peername(Socket) ->
    try
        inet:peername(Socket)
    catch
        _:_ -> unavailable
    end.
