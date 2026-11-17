%% Test support for MCP client lifecycle tests: builds client transports
%% for the fake stdio server and a minimal modern HTTP fake, and reports
%% real port and socket termination.
-module(albedo_mcp_client_test_support).
-export([
    stdio_transport/2,
    file_exists/1,
    wait_file/2,
    port_count/1,
    start_http_fake/0,
    http_transport/1,
    http_hold_calls/1,
    http_await_held/2,
    http_await_closed/2,
    http_stop/1,
    anonymous_workers/0
]).

stdio_transport(Mode, Delay) ->
    Unique =
        integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++
            integer_to_list(erlang:unique_integer([positive])),
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "albedo-mcp-client-test-" ++ Unique),
    ok = file:make_dir(Dir),
    case Mode of
        <<>> -> ok;
        _ -> ok = file:write_file(Dir ++ "/mode", Mode)
    end,
    case Delay of
        <<>> -> ok;
        _ -> ok = file:write_file(Dir ++ "/delay", Delay)
    end,
    {ok, Cwd} = file:get_cwd(),
    Script = filename:join([Cwd, "..", "..", "e2e", "fake_mcp_server.py"]),
    Python =
        case os:find_executable("python3") of
            false -> "python3";
            Path -> Path
        end,
    Closed = Dir ++ "/closed",
    PidFile = Dir ++ "/server-pid",
    Env = [
        {"FAKE_MCP_CONTROL", Dir},
        {"FAKE_MCP_CLOSED", Closed},
        {"FAKE_MCP_PIDFILE", PidFile}
    ],
    Transport = {stdio, list_to_binary(Python), [list_to_binary(Script)], Env},
    {Transport, list_to_binary(Dir), list_to_binary(Closed), list_to_binary(PidFile)}.

file_exists(Path) when is_binary(Path) ->
    filelib:is_file(binary_to_list(Path)).

wait_file(Path, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_file_loop(Path, Deadline).

wait_file_loop(Path, Deadline) ->
    case file_exists(Path) of
        true ->
            true;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(5),
                    wait_file_loop(Path, Deadline);
                false ->
                    false
            end
    end.

port_count(Pid) ->
    length([
        Port
     || Port <- erlang:ports(),
        case erlang:port_info(Port, connected) of
            {connected, Pid} -> true;
            _ -> false
        end
    ]).

%% Minimal 2026-07-28 HTTP fake. The controller owns the listener state;
%% handlers ask it whether a tools/call should be held open.

start_http_fake() ->
    spawn(fun() ->
        {ok, Listen} = gen_tcp:listen(0, [
            binary,
            {packet, raw},
            {active, false},
            {reuseaddr, true},
            {ip, {127, 0, 0, 1}}
        ]),
        {ok, Port} = inet:port(Listen),
        Controller = self(),
        spawn_link(fun() -> accept_loop(Listen, Controller) end),
        http_loop(#{
            port => Port,
            hold => false,
            held => 0,
            closed => 0,
            held_waiters => [],
            closed_waiters => []
        })
    end).

http_transport(Controller) ->
    Ref = make_ref(),
    Controller ! {http_call, self(), Ref, port},
    receive
        {Ref, Port} -> ok
    end,
    Url = iolist_to_binary(io_lib:format("http://127.0.0.1:~p/mcp", [Port])),
    {http, Url, [], none}.

http_hold_calls(Controller) ->
    Controller ! http_hold,
    nil.

http_await_held(Controller, TimeoutMs) ->
    await_event(Controller, await_held, TimeoutMs).

http_await_closed(Controller, TimeoutMs) ->
    await_event(Controller, await_closed, TimeoutMs).

await_event(Controller, Kind, TimeoutMs) ->
    Ref = make_ref(),
    Controller ! {Kind, self(), Ref},
    receive
        {Ref, Value} -> Value
    after TimeoutMs -> false
    end.

http_stop(Controller) ->
    exit(Controller, kill),
    nil.

http_loop(State) ->
    receive
        http_hold ->
            http_loop(State#{hold := true});
        http_hold_replies ->
            http_loop(State#{hold := replies});
        {held, _Handler} ->
            Waiters = maps:get(held_waiters, State),
            [From ! {Ref, true} || {From, Ref} <- Waiters],
            http_loop(State#{
                held := maps:get(held, State) + 1,
                held_waiters := []
            });
        {closed, _Handler} ->
            Waiters = maps:get(closed_waiters, State),
            [From ! {Ref, true} || {From, Ref} <- Waiters],
            http_loop(State#{
                closed := maps:get(closed, State) + 1,
                closed_waiters := []
            });
        {http_call, From, Ref, port} ->
            From ! {Ref, maps:get(port, State)},
            http_loop(State);
        {should_hold, From, Ref, Body} ->
            Hold =
                case maps:get(hold, State) of
                    replies -> not maps:is_key(<<"method">>, json:decode(Body));
                    true -> binary:match(Body, <<"tools/call">>) =/= nomatch;
                    false -> false
                end,
            From ! {Ref, Hold},
            http_loop(State);
        {await_held, From, Ref} ->
            case maps:get(held, State) > 0 of
                true ->
                    From ! {Ref, true},
                    http_loop(State);
                false ->
                    http_loop(State#{
                        held_waiters :=
                            [{From, Ref} | maps:get(held_waiters, State)]
                    })
            end;
        {await_closed, From, Ref} ->
            case maps:get(closed, State) > 0 of
                true ->
                    From ! {Ref, true},
                    http_loop(State);
                false ->
                    http_loop(State#{
                        closed_waiters :=
                            [{From, Ref} | maps:get(closed_waiters, State)]
                    })
            end
    end.

accept_loop(Listen, Controller) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            spawn_link(fun() -> handle(Socket, Controller) end),
            accept_loop(Listen, Controller);
        {error, _} ->
            ok
    end.

handle(Socket, Controller) ->
    case read_request(Socket, <<>>) of
        {ok, Body} ->
            dispatch(Socket, Controller, Body);
        {error, _} ->
            Controller ! {closed, self()},
            gen_tcp:close(Socket)
    end.

dispatch(Socket, Controller, Body) ->
    case binary:match(Body, <<"server/discover">>) of
        {_, _} ->
            #{<<"id">> := Id} = json:decode(Body),
            Result = #{
                <<"resultType">> => <<"complete">>,
                <<"supportedVersions">> => [<<"2026-07-28">>],
                <<"capabilities">> => #{}
            },
            respond(Socket, Id, Result);
        nomatch ->
            Ref = make_ref(),
            Controller ! {should_hold, self(), Ref, Body},
            Hold =
                receive
                    {Ref, Value} -> Value
                end,
            case Hold of
                true ->
                    Controller ! {held, self()},
                    case gen_tcp:recv(Socket, 0) of
                        {error, _} -> Controller ! {closed, self()}
                    end,
                    gen_tcp:close(Socket);
                false ->
                    case json:decode(Body) of
                        #{<<"id">> := Id, <<"method">> := <<"ownership/ping">>} ->
                            respond_frames(Socket, [
                                #{
                                    <<"jsonrpc">> => <<"2.0">>,
                                    <<"id">> => <<"server-ping">>,
                                    <<"method">> => <<"ping">>
                                },
                                #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => #{}}
                            ]);
                        #{<<"id">> := Id, <<"method">> := _} ->
                            respond(Socket, Id, #{<<"content">> => []});
                        _ ->
                            gen_tcp:send(
                                Socket, <<"HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\n\r\n">>
                            ),
                            gen_tcp:close(Socket)
                    end
            end
    end.

respond(Socket, Id, Result) ->
    respond_frames(Socket, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}).

respond_frames(Socket, Frames) ->
    Body = iolist_to_binary(json:encode(Frames)),
    Head = io_lib:format(
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n"
        "content-length: ~p\r\n\r\n",
        [byte_size(Body)]
    ),
    gen_tcp:send(Socket, [Head, Body]),
    gen_tcp:close(Socket).

read_request(Socket, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {At, 4} ->
            Head = binary:part(Acc, 0, At),
            Rest = binary:part(Acc, At + 4, byte_size(Acc) - At - 4),
            Length = content_length(Head),
            read_body(Socket, Rest, Length);
        nomatch ->
            case gen_tcp:recv(Socket, 0, 5000) of
                {ok, Bytes} -> read_request(Socket, <<Acc/binary, Bytes/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

read_body(_Socket, Body, Length) when byte_size(Body) >= Length ->
    {ok, binary:part(Body, 0, Length)};
read_body(Socket, Body, Length) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, Bytes} -> read_body(Socket, <<Body/binary, Bytes/binary>>, Length);
        {error, Reason} -> {error, Reason}
    end.

content_length(Head) ->
    Lines = binary:split(string:lowercase(Head), <<"\r\n">>, [global]),
    case [V || <<"content-length:", V/binary>> <- Lines] of
        [Value] -> binary_to_integer(string:trim(Value));
        _ -> 0
    end.

%% Trace actual loop states, rather than depending on the private State tuple
%% layout. A completed POST's pid must no longer be retained anywhere in it.
anonymous_workers() ->
    ClientModule = 'albedo_ext_mcp@client',
    HttpModule = 'albedo_ext_mcp@http',
    Fake = start_http_fake(),
    {ok, Client} = ClientModule:start(http_transport(Fake), 5000, self()),
    ClientPid = ClientModule:pid(Client),
    erlang:trace_pattern({ClientModule, loop, 1}, true, [local]),
    erlang:trace_pattern({HttpModule, post, 8}, true, [local]),
    erlang:trace(ClientPid, true, [call, set_on_spawn, {tracer, self()}]),
    try
        lists:foreach(
            fun(_) ->
                {ok, _} = ClientModule:request(Client, <<"ownership/ping">>, <<"{}">>, 5000),
                Worker = anonymous_post(HttpModule),
                await_process(Worker),
                Delivered = erlang:trace_delivered(ClientPid),
                receive
                    {trace_delivered, ClientPid, Delivered} -> ok
                end,
                discard_states(ClientPid, ClientModule),
                {ok, nil} = ClientModule:transfer(Client, self()),
                await_retired(ClientPid, ClientModule, Worker)
            end,
            lists:seq(1, 3)
        ),
        Fake ! http_hold_replies,
        {ok, _} = ClientModule:request(Client, <<"ownership/ping">>, <<"{}">>, 5000),
        Active = anonymous_post(HttpModule),
        true = http_await_held(Fake, 5000),
        ClientModule:close(Client),
        await_process(ClientPid),
        await_process(Active),
        true = http_await_closed(Fake, 5000),
        true
    after
        try
            ClientModule:close(Client)
        catch
            _:_ -> ok
        end,
        exit(ClientPid, kill),
        await_process(ClientPid),
        http_stop(Fake),
        erlang:trace_pattern({ClientModule, loop, 1}, false, [local]),
        erlang:trace_pattern({HttpModule, post, 8}, false, [local])
    end.

anonymous_post(HttpModule) ->
    receive
        {trace, Worker, call, {HttpModule, post, [_, _, _, none | _]}} -> Worker
    after 5000 -> error(no_anonymous_post)
    end.

await_process(Pid) ->
    Monitor = monitor(process, Pid),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 -> error({process_survived, Pid})
    end.

discard_states(Client, Module) ->
    receive
        {trace, Client, call, {Module, loop, [_]}} -> discard_states(Client, Module)
    after 0 -> ok
    end.

await_retired(Client, Module, Worker) ->
    receive
        {trace, Client, call, {Module, loop, [State]}} ->
            false = contains_pid(State, Worker)
    after 5000 -> error(no_client_state)
    end.

contains_pid(Pid, Pid) -> true;
contains_pid(Value, Pid) when is_tuple(Value) -> contains_pid(tuple_to_list(Value), Pid);
contains_pid(Value, Pid) when is_map(Value) -> contains_pid(maps:to_list(Value), Pid);
contains_pid([Head | Tail], Pid) -> contains_pid(Head, Pid) orelse contains_pid(Tail, Pid);
contains_pid(_, _) -> false.
