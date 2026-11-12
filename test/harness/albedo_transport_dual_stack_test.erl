%% A host that publishes one address family, or a network that resolves one,
%% must still connect. E2E cannot control name resolution, so this registers
%% names with only an IPv4 or IPv6 address and checks that the streaming
%% transport and the httpc front door reach the host over whichever family
%% answers, even when the other refuses.
-module(albedo_transport_dual_stack_test).
-include_lib("eunit/include/eunit.hrl").

-define(V4, {127, 0, 0, 1}).
-define(V6, {0, 0, 0, 0, 0, 0, 0, 1}).

only_ipv6_name_connects_test() ->
    with_listener(?V6, fun(Port) ->
        with_hosts([{?V6, "v6-only.dual-stack.test"}], fun() ->
            ?assertEqual(ok, fetch("v6-only.dual-stack.test", Port))
        end)
    end).

only_ipv4_name_connects_test() ->
    with_listener(?V4, fun(Port) ->
        with_hosts([{?V4, "v4-only.dual-stack.test"}], fun() ->
            ?assertEqual(ok, fetch("v4-only.dual-stack.test", Port))
        end)
    end).

refusing_family_does_not_block_the_other_test() ->
    %% Both families resolve; only IPv6 listens on the port, so IPv4 is refused.
    with_listener(?V6, fun(Port) ->
        with_hosts(
            [{?V4, "both.dual-stack.test"}, {?V6, "both.dual-stack.test"}],
            fun() -> ?assertEqual(ok, fetch("both.dual-stack.test", Port)) end
        )
    end).

unresolvable_name_reports_the_failure_test() ->
    ?assertMatch(
        {error, {transport_error, <<"connection failed: nxdomain">>}},
        albedo_openai_transport:open(
            <<"GET">>, <<"http://missing.dual-stack.test/">>, [], <<>>, 2000
        )
    ).

refused_connection_reports_refusal_not_a_missing_family_test() ->
    with_hosts([{?V4, "closed.dual-stack.test"}], fun() ->
        ?assertMatch(
            {error, {transport_error, <<"connection failed: econnrefused">>}},
            albedo_openai_transport:open(
                <<"GET">>, <<"http://closed.dual-stack.test:1/">>, [], <<>>, 2000
            )
        )
    end).

losing_attempt_leaves_nothing_behind_test() ->
    with_listener(?V6, fun(Port) ->
        with_hosts(
            [{?V4, "clean.dual-stack.test"}, {?V6, "clean.dual-stack.test"}],
            fun() ->
                ok = fetch("clean.dual-stack.test", Port),
                ?assertEqual({messages, []}, process_info(self(), messages))
            end
        )
    end).

only_ipv6_name_reaches_httpc_front_door_test() ->
    with_listener(?V6, fun(Port) ->
        with_hosts([{?V6, "httpc-v6.dual-stack.test"}], fun() ->
            URL = iolist_to_binary(io_lib:format("http://httpc-v6.dual-stack.test:~B/", [Port])),
            ?assertMatch(
                {ok, {200, _, <<"ok">>}}, albedo_http:request(get, URL, [], none, 3000, 3000)
            )
        end)
    end).

only_ipv4_name_reaches_httpc_front_door_test() ->
    with_listener(?V4, fun(Port) ->
        with_hosts([{?V4, "httpc-v4.dual-stack.test"}], fun() ->
            URL = iolist_to_binary(io_lib:format("http://httpc-v4.dual-stack.test:~B/", [Port])),
            ?assertMatch(
                {ok, {200, _, <<"ok">>}}, albedo_http:request(get, URL, [], none, 3000, 3000)
            )
        end)
    end).

fetch(Host, Port) ->
    URL = iolist_to_binary(io_lib:format("http://~s:~B/", [Host, Port])),
    {ok, Connection} = albedo_openai_transport:open(<<"GET">>, URL, [], <<>>, 3000),
    try
        {ok, {headers, 200, _, false}} = albedo_openai_transport:receive_message(Connection),
        {ok, {data, <<"ok">>, true}} = albedo_openai_transport:receive_message(Connection),
        ok
    after
        albedo_openai_transport:close(Connection)
    end.

%% A one-shot HTTP answer on the loopback address of one family.
with_listener(Address, Run) ->
    case
        gen_tcp:listen(0, [
            binary, {ip, Address}, {active, false}, {reuseaddr, true}, inet_family(Address)
        ])
    of
        {ok, Listen} ->
            {ok, Port} = inet:port(Listen),
            Server = spawn_link(fun() -> serve(Listen) end),
            try
                Run(Port)
            after
                unlink(Server),
                exit(Server, kill),
                gen_tcp:close(Listen)
            end;
        {error, _} ->
            %% No loopback in this family on this machine: nothing to test.
            ok
    end.

inet_family(Address) when tuple_size(Address) =:= 4 -> inet;
inet_family(_) -> inet6.

serve(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            {ok, _} = gen_tcp:recv(Socket, 0, 3000),
            ok = gen_tcp:send(
                Socket,
                <<"HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok">>
            ),
            gen_tcp:close(Socket),
            serve(Listen);
        {error, _} ->
            ok
    end.

%% Names resolve from the in-memory host table for the test's duration.
with_hosts(Hosts, Run) ->
    Previous = inet_db:res_option(lookup),
    inet_db:set_lookup([file | Previous]),
    [ok = inet_db:add_host(Address, [Name]) || {Address, Name} <- Hosts],
    try
        Run()
    after
        [inet_db:del_host(Address) || {Address, _} <- Hosts],
        inet_db:set_lookup(Previous)
    end.
