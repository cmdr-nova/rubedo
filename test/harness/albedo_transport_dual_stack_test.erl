%% A host that publishes one address family, or a network that resolves one,
%% must still connect. E2E cannot control name resolution, so this registers
%% names with only an IPv4 or IPv6 address and checks that the streaming
%% transport and the httpc front door reach the host over whichever family
%% answers, even when the other refuses.
-module(albedo_transport_dual_stack_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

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
        'albedo@openai_api@transport':open_method(
            'albedo@openai_api@transport':options(),
            <<"GET">>,
            <<"http://missing.dual-stack.test/">>,
            [],
            <<>>,
            2000
        )
    ).

refused_connection_reports_refusal_not_a_missing_family_test() ->
    with_hosts([{?V4, "closed.dual-stack.test"}], fun() ->
        ?assertMatch(
            {error, {transport_error, <<"connection failed: econnrefused">>}},
            'albedo@openai_api@transport':open_method(
                'albedo@openai_api@transport':options(),
                <<"GET">>,
                <<"http://closed.dual-stack.test:1/">>,
                [],
                <<>>,
                2000
            )
        )
    end).

%% Both orientations matter: the TCP winner must not decide the TLS winner.
https_uses_the_family_that_completes_verified_tls_test() ->
    lists:foreach(
        fun(Stalled) ->
            with_tls_servers([?V4, ?V6], Stalled, fun(Port, Servers, Ref) ->
                with_hosts([{?V4, "tls.dual-stack.test"}, {?V6, "tls.dual-stack.test"}], fun() ->
                    ?assertEqual(ok, fetch_url(tls_url("tls.dual-stack.test", Port), 2000)),
                    await_servers(Servers, Ref)
                end)
            end)
        end,
        [?V4, ?V6]
    ).

https_establishment_uses_one_budget_and_closes_timed_out_sockets_test() ->
    with_tls_servers([?V4], ?V4, fun(Port, Servers, Ref) ->
        with_hosts([{?V4, "tls.dual-stack.test"}], fun() ->
            Started = erlang:monotonic_time(millisecond),
            ?assertEqual(
                {error, timed_out},
                'albedo@openai_api@transport':open_method(
                    'albedo@openai_api@transport':options(),
                    <<"GET">>,
                    tls_url("tls.dual-stack.test", Port),
                    [],
                    <<>>,
                    250
                )
            ),
            Elapsed = erlang:monotonic_time(millisecond) - Started,
            %% Allows scheduling overhead, but not the old extra 1000 ms wait.
            ?assert(Elapsed < 750),
            await_servers(Servers, Ref)
        end)
    end).

caller_death_closes_an_in_progress_tls_attempt_test() ->
    with_tls_servers([?V4], ?V4, fun(Port, Servers, Ref) ->
        with_hosts([{?V4, "tls.dual-stack.test"}], fun() ->
            {Caller, Monitor} = spawn_monitor(fun() ->
                'albedo@openai_api@transport':open_method(
                    'albedo@openai_api@transport':options(),
                    <<"GET">>,
                    tls_url("tls.dual-stack.test", Port),
                    [],
                    <<>>,
                    10000
                )
            end),
            receive
                {Ref, accepted, _} -> ok
            after 3000 -> error(no_tls_connection)
            end,
            exit(Caller, kill),
            receive
                {'DOWN', Monitor, process, Caller, killed} -> ok
            after 3000 -> error(caller_still_alive)
            end,
            await_servers(Servers, Ref)
        end)
    end).

https_checks_dns_and_ip_certificate_identity_test() ->
    lists:foreach(
        fun({Address, Host, Expected}) ->
            with_tls_servers([Address], none, fun(Port, Servers, Ref) ->
                with_hosts([{Address, Host}], fun() ->
                    Result = fetch_url(tls_url(Host, Port), 2000),
                    case Expected of
                        trusted -> ?assertEqual(ok, Result);
                        wrong_name -> ?assertMatch({error, {transport_error, _}}, Result)
                    end,
                    await_servers(Servers, Ref)
                end)
            end)
        end,
        [
            {?V4, "tls.dual-stack.test", trusted},
            {?V4, "127.0.0.1", trusted},
            {?V6, "[::1]", trusted},
            {?V4, "wrong.dual-stack.test", wrong_name}
        ]
    ).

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
    fetch_url(URL, 3000).

fetch_url(URL, Timeout) ->
    case
        'albedo@openai_api@transport':open_method(
            'albedo@openai_api@transport':options(), <<"GET">>, URL, [], <<>>, Timeout
        )
    of
        {error, _} = Error -> Error;
        {ok, Connection} -> read_response(Connection)
    end.

read_response(Connection) ->
    try
        {ok, {headers, 200, _, false}} = 'albedo@openai_api@transport':'receive'(Connection),
        {ok, {data, <<"ok">>, true}} = 'albedo@openai_api@transport':'receive'(Connection),
        ok
    after
        'albedo@openai_api@transport':close(Connection)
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
    PreviousHosts = [{Address, Names} || {host, Address, Names} <- inet_db:get_rc()],
    inet_db:set_lookup([file | Previous]),
    [ok = inet_db:add_host(Address, [Name]) || {Address, Name} <- Hosts],
    try
        Run()
    after
        [inet_db:del_host(Address) || {Address, _} <- Hosts],
        [inet_db:add_host(Address, Names) || {Address, Names} <- PreviousHosts],
        inet_db:set_lookup(Previous)
    end.

%% Raw listeners let one family accept TCP without completing its TLS handshake.
%% The other uses a real certificate signed by a temporary trusted root.
with_tls_servers(Addresses, Stalled, Run) ->
    {ok, _} = application:ensure_all_started(ssl),
    PreviousRoots = public_key:cacerts_get(),
    Name = #'Extension'{
        extnID = ?'id-ce-subjectAltName',
        critical = false,
        extnValue = [
            {dNSName, "tls.dual-stack.test"},
            {iPAddress, <<127, 0, 0, 1>>},
            {iPAddress, <<0:120, 1>>}
        ]
    },
    Key = [{key, {namedCurve, ?secp256r1}}, {digest, sha256}],
    #{server_config := Config, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => Key, intermediates => [], peer => [{extensions, [Name]} | Key]},
        client_chain => #{root => Key, intermediates => [], peer => Key}
    }),
    ok = load_roots(proplists:get_value(cacerts, Client)),
    Ref = make_ref(),
    Parent = self(),
    {Listeners, Port} = tls_listeners(Addresses, 0, []),
    Gate = spawn(fun() -> release_accepted(length(Listeners), []) end),
    Servers = [
        spawn_monitor(fun() -> tls_serve(Listen, Address =:= Stalled, Config, Parent, Ref, Gate) end)
     || {Address, Listen} <- Listeners
    ],
    try
        Run(Port, Servers, Ref)
    after
        exit(Gate, kill),
        [exit(Pid, kill) || {Pid, _} <- Servers],
        [gen_tcp:close(Listen) || {_, Listen} <- Listeners],
        [erlang:demonitor(Monitor, [flush]) || {_, Monitor} <- Servers],
        load_roots([Der || #cert{der = Der} <- PreviousRoots]),
        flush_server_messages(Ref)
    end.

tls_listeners([], Port, Acc) ->
    {lists:reverse(Acc), Port};
tls_listeners([Address | Rest], Port, Acc) ->
    FamilyOptions =
        case Address of
            ?V6 -> [inet6, {ipv6_v6only, true}];
            _ -> [inet]
        end,
    {ok, Listen} = gen_tcp:listen(Port, [
        binary, {ip, Address}, {active, false}, {reuseaddr, true} | FamilyOptions
    ]),
    {ok, ActualPort} = inet:port(Listen),
    tls_listeners(Rest, ActualPort, [{Address, Listen} | Acc]).

%% Neither handshake advances until every TCP attempt reaches its listener.
release_accepted(0, Accepted) ->
    [Pid ! proceed || Pid <- Accepted];
release_accepted(Left, Accepted) ->
    receive
        {accepted, Pid} -> release_accepted(Left - 1, [Pid | Accepted])
    end.

tls_serve(Listen, Stalled, Config, Parent, Ref, Gate) ->
    {ok, Socket} = gen_tcp:accept(Listen, 5000),
    Parent ! {Ref, accepted, self()},
    Gate ! {accepted, self()},
    receive
        proceed -> ok
    after 5000 -> error(other_family_did_not_connect)
    end,
    case Stalled of
        true ->
            await_peer_close(Socket);
        false ->
            case ssl:handshake(Socket, Config, 3000) of
                {ok, Secure} ->
                    {ok, Request} = ssl:recv(Secure, 0, 3000),
                    true = binary:match(Request, <<"GET ">>) =/= nomatch,
                    ok = ssl:send(
                        Secure,
                        <<"HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok">>
                    ),
                    ssl:close(Secure);
                {error, _} ->
                    gen_tcp:close(Socket)
            end
    end.

await_peer_close(Socket) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, _Handshake} -> await_peer_close(Socket);
        {error, closed} -> ok;
        Other -> error({peer_not_closed, Other})
    end.

await_servers([], _Ref) ->
    ok;
await_servers([{Pid, Monitor} | Rest], Ref) ->
    receive
        {Ref, accepted, Pid} -> await_servers([{Pid, Monitor} | Rest], Ref);
        {'DOWN', Monitor, process, Pid, normal} -> await_servers(Rest, Ref);
        {'DOWN', Monitor, process, Pid, Reason} -> error({tls_server_failed, Reason})
    after 5000 -> error({tls_server_still_running, Pid})
    end.

flush_server_messages(Ref) ->
    receive
        {Ref, accepted, _} -> flush_server_messages(Ref)
    after 0 -> ok
    end.

tls_url(Host, Port) -> iolist_to_binary(io_lib:format("https://~s:~B/", [Host, Port])).

load_roots(Roots) ->
    Path = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-dual-stack-ca-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".pem"
    ),
    ok = file:write_file(
        Path, public_key:pem_encode([{'Certificate', Der, not_encrypted} || Der <- Roots])
    ),
    try
        public_key:cacerts_load(Path)
    after
        file:delete(Path)
    end.
