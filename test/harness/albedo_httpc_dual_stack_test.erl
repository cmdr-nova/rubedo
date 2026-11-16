%% A host that publishes one address family, or a network that resolves one,
%% must still connect. E2E cannot control name resolution, so this registers
%% names with only an IPv4 or IPv6 address and checks that the httpc front
%% door in albedo_httpc.erl reaches the host over whichever family answers.
%% albedo_http's own tests cover the streaming client.
-module(albedo_httpc_dual_stack_test).
-include_lib("eunit/include/eunit.hrl").

-define(V4, {127, 0, 0, 1}).
-define(V6, {0, 0, 0, 0, 0, 0, 0, 1}).

only_ipv6_name_reaches_httpc_front_door_test() ->
    with_listener(?V6, fun(Port) ->
        with_hosts([{?V6, "httpc-v6.dual-stack.test"}], fun() ->
            URL = iolist_to_binary(io_lib:format("http://httpc-v6.dual-stack.test:~B/", [Port])),
            ?assertMatch(
                {ok, {200, _, <<"ok">>}}, albedo_httpc:request(get, URL, [], none, 3000, 3000)
            )
        end)
    end).

only_ipv4_name_reaches_httpc_front_door_test() ->
    with_listener(?V4, fun(Port) ->
        with_hosts([{?V4, "httpc-v4.dual-stack.test"}], fun() ->
            URL = iolist_to_binary(io_lib:format("http://httpc-v4.dual-stack.test:~B/", [Port])),
            ?assertMatch(
                {ok, {200, _, <<"ok">>}}, albedo_httpc:request(get, URL, [], none, 3000, 3000)
            )
        end)
    end).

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
