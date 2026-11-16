%% open_once must inherit upstream method, request-guard and clock contracts
%% without inheriting pooled retries. E2E cannot inspect captured guards or
%% transport retry state or socket budgets, nor insert a refusal immediately
%% before HTTP write or malformed internal headers rejected by public APIs.
-module(albedo_transport_once_test).
-include_lib("eunit/include/eunit.hrl").

invalid_headers_never_connect_test_() ->
    [
        ?_test(invalid_headers_never_connect(Headers))
     || Headers <- [
            [{<<>>, <<"value">>}],
            [{<<"bad name">>, <<"value">>}],
            [{<<"name:injected">>, <<"value">>}],
            [{<<"name">>, <<"value\rInjected: yes">>}],
            [{<<"name">>, <<"value\nInjected: yes">>}],
            [{name, <<"value">>}],
            [{<<"name">>, value}],
            [malformed]
        ]
    ].

invalid_headers_never_connect(Headers) ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {packet, raw}
    ]),
    {ok, {_, Port}} = inet:sockname(Listen),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/images", [Port])),
    try
        ?assertEqual(
            {error, invalid_headers},
            'albedo@openai_api@transport':open_once(
                'albedo@openai_api@transport':options(), URL, Headers, <<"payload">>, 2000
            )
        ),
        %% A completed connect would be queued even with no acceptor running.
        case gen_tcp:accept(Listen, 0) of
            {ok, Unexpected} ->
                gen_tcp:close(Unexpected),
                error(invalid_headers_opened_connection);
            Result ->
                ?assertEqual({error, timeout}, Result)
        end
    after
        gen_tcp:close(Listen)
    end.

network_budget_ignores_scaled_clock_test() ->
    Previous = albedo_clock:scale(),
    Fixture = albedo_transport_request_guard_fixture:start(keep_alive),
    albedo_clock:set_scale(10),
    try
        ?assertEqual(210, albedo_clock:delay_ms(2100)),
        URL = albedo_transport_request_guard_fixture:url(Fixture),
        {ok, Connection} = 'albedo@openai_api@transport':open_once(
            'albedo@openai_api@transport':options(), URL, [], <<"payload">>, 2100
        ),
        try
            Captured = state(Connection),
            ?assertEqual(2100, maps:get(timeout, Captured)),
            ?assertEqual(
                {ok, [{send_timeout, 2100}]},
                inet:getopts(maps:get(socket, Captured), [send_timeout])
            ),
            ?assertEqual(none, maps:get(retry, Captured)),
            ?assertMatch(
                {ok, {headers, 200, _, false}},
                'albedo@openai_api@transport':'receive'(Connection)
            ),
            ?assertEqual(
                {ok, {data, <<"ok">>, true}},
                'albedo@openai_api@transport':'receive'(Connection)
            )
        after
            'albedo@openai_api@transport':close(Connection)
        end
    after
        albedo_clock:set_scale(Previous),
        albedo_transport_request_guard_fixture:stop(Fixture)
    end.

refused_guard_writes_no_bytes_test() ->
    Fixture = albedo_transport_request_guard_fixture:start(keep_alive),
    try
        URL = albedo_transport_request_guard_fixture:url(Fixture),
        Guard = fun() ->
            ?assert(albedo_transport_request_guard_fixture:connected(Fixture, 1)),
            {error, <<"cancelled before write">>}
        end,
        ?assertEqual(
            {error, {request_refused, <<"cancelled before write">>}},
            'albedo@openai_api@transport':open_once(
                guarded(Guard), URL, [], <<"image prompt">>, 2000
            )
        ),
        ?assert(albedo_transport_request_guard_fixture:closed(Fixture, 1)),
        ?assertEqual({1, 0, 0}, albedo_transport_request_guard_fixture:stats(Fixture))
    after
        albedo_transport_request_guard_fixture:stop(Fixture)
    end.

fresh_even_with_idle_connection_test() ->
    Fixture = albedo_transport_request_guard_fixture:start(keep_alive),
    try
        URL = albedo_transport_request_guard_fixture:url(Fixture),
        {ok, First} = 'albedo@openai_api@transport':open(
            'albedo@openai_api@transport':options(), URL, [], <<"first">>, 2000
        ),
        finish(First),
        {ok, Second} = 'albedo@openai_api@transport':open_once(
            'albedo@openai_api@transport':options(), URL, [], <<"second">>, 2000
        ),
        try
            ?assert(albedo_transport_request_guard_fixture:connected(Fixture, 2)),
            ?assertEqual(none, maps:get(retry, state(Second))),
            ?assert(albedo_transport_request_guard_fixture:requested(Fixture, 2))
        after
            'albedo@openai_api@transport':close(Second)
        end
    after
        albedo_transport_request_guard_fixture:stop(Fixture)
    end.

post_guard_timeout_and_early_close_test() ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {packet, raw}
    ]),
    {ok, {_, Port}} = inet:sockname(Listen),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/images", [Port])),
    Parent = self(),
    Tag = make_ref(),
    {Server, Monitor} = spawn_monitor(fun() ->
        {ok, Socket} = gen_tcp:accept(Listen),
        Request = read_request(Socket, <<>>),
        Parent ! {Tag, Request},
        gen_tcp:close(Socket)
    end),
    Guard = fun() -> {ok, nil} end,
    try
        {ok, Connection} = 'albedo@openai_api@transport':open_once(
            guarded(Guard), URL, [], <<"payload">>, 2100
        ),
        try
            Captured = state(Connection),
            ?assertEqual({some, Guard}, maps:get(guard, Captured)),
            ?assertEqual(2100, maps:get(timeout, Captured)),
            ?assertEqual(none, maps:get(retry, Captured)),
            Request =
                receive
                    {Tag, Bytes} -> Bytes
                after 2000 -> error(no_request)
                end,
            ?assertMatch(<<"POST /images HTTP/1.1\r\n", _/binary>>, Request),
            ?assertNotEqual(nomatch, binary:match(Request, <<"content-length: 7\r\n">>)),
            ?assertMatch({error, _}, 'albedo@openai_api@transport':'receive'(Connection)),
            %% Failed reads cannot resurrect the side-effecting request.
            ?assertEqual(none, maps:get(retry, state(Connection))),
            ?assertMatch({error, _}, 'albedo@openai_api@transport':'receive'(Connection))
        after
            'albedo@openai_api@transport':close(Connection)
        end,
        receive
            {'DOWN', Monitor, process, Server, normal} -> ok
        after 2000 -> error(server_did_not_finish)
        end
    after
        gen_tcp:close(Listen),
        exit(Server, kill),
        erlang:demonitor(Monitor, [flush])
    end.

%% The transport's default options with Guard as their admission check, the
%% record's last field.
guarded(Guard) ->
    Options = 'albedo@openai_api@transport':options(),
    setelement(tuple_size(Options), Options, {some, Guard}).

%% The fields of transport.gleam's connection state these tests inspect.
state({albedo_http, Owner, Ref}) when Owner =:= self() ->
    {state, Socket, _Transport, _Key, Timeout, _Phase, _Reusable, Guard, Retry, _, _} =
        get({albedo_openai_transport, Ref}),
    #{socket => Socket, timeout => Timeout, guard => Guard, retry => Retry}.

finish(Connection) ->
    try
        ?assertMatch(
            {ok, {headers, 200, _, false}},
            'albedo@openai_api@transport':'receive'(Connection)
        ),
        ?assertEqual(
            {ok, {data, <<"ok">>, true}},
            'albedo@openai_api@transport':'receive'(Connection)
        )
    after
        'albedo@openai_api@transport':close(Connection)
    end.

read_request(Socket, Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        {End, 4} when byte_size(Buffer) >= End + 4 + 7 -> Buffer;
        _ ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 2000),
            read_request(Socket, <<Buffer/binary, Bytes/binary>>)
    end.
