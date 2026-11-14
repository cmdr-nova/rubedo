-module(albedo_mcp_ownership_test_support).
-export([
    cached_preparation/0,
    cache_save_failure/0,
    cold_ownership/0,
    connector_attempts/0,
    gate_link/7,
    gate_discover/4,
    gate_transfer/2
]).
-define(CLIENT, 'albedo@harness@extensions@mcp@client').
-define(CONNECTOR, 'albedo@harness@extensions@mcp@connector').
-define(CATALOGUE, 'albedo@harness@extensions@mcp@catalogue').
-define(NATIVE, albedo_mcp_ownership_copy).

%% Cached preparation must return without opening a transport. Connector
%% business remains gated until composition adopts the returned bundle.
cached_preparation() ->
    Runtime = spawn(fun runtime/0),
    {ok, Catalogues} = albedo_mcp:probe_overlay(overlay(), <<>>),
    Lookup = fun(Name, Fingerprint) ->
        {Name, Fingerprint, Bytes} = lists:keyfind(Name, 1, Catalogues),
        {some, Bytes}
    end,
    try
        {ok, Handle} = albedo_mcp:prepare_overlay(
            overlay(),
            <<>>,
            Lookup,
            fun(_, _, _) -> error(unexpected_cold_save) end,
            self(),
            Runtime
        ),
        try
            #{servers := Servers, watcher := Watcher} = Handle,
            2 = length(Servers),
            Workers = [Watcher | [maps:get(connector, Server) || Server <- Servers]],
            true = lists:all(fun(Pid) -> not has_port(Pid) end, Workers),
            Resources = resources(Workers),
            nil = albedo_mcp:close(Handle),
            assert_down(Resources),
            true
        after
            albedo_mcp:close(Handle)
        end
    after
        kill_wait(Runtime)
    end.

%% A thrown save after the second cold allocation must retire both clients,
%% including the earlier member that has not reached a connector yet.
cache_save_failure() ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Preparer, PM} = spawn_monitor(fun() ->
        Save = fun(Name, _, _) ->
            case Name of
                <<"a">> ->
                    nil;
                <<"b">> ->
                    {monitored_by, Monitoring} = process_info(self(), monitored_by),
                    Controller ! {allocated, self(), [Pid || Pid <- Monitoring, has_port(Pid)]},
                    receive
                        fail_save -> error(cache_save_failed)
                    end
            end
        end,
        Result = albedo_mcp:prepare_overlay(
            overlay(),
            <<>>,
            fun(_, _) -> none end,
            Save,
            self(),
            Runtime
        ),
        Controller ! {save_result, self(), Result},
        receive
            finish -> ok
        end
    end),
    try
        Clients =
            receive
                {allocated, Preparer, Allocated} -> Allocated
            after 10000 -> error(no_cold_clients)
            end,
        2 = length(Clients),
        Resources = resources(Clients),
        Preparer ! fail_save,
        receive
            {save_result, Preparer, {error, _}} -> ok
        after 10000 -> error(save_failure_hung)
        end,
        %% The preparer and runtime still live, so monitor death cannot hide
        %% missing explicit cleanup at either allocation boundary.
        true = is_process_alive(Preparer),
        true = is_process_alive(Runtime),
        assert_down(Resources),
        true
    after
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(PM, [flush])
    end.

cold_ownership() ->
    lists:foreach(fun cold/1, [
        between_clients,
        during_save,
        runtime_during_save,
        before_adoption,
        runtime_before,
        runtime_after
    ]),
    true.

cold(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    Save = fun(Name, _, _) ->
        {monitored_by, Clients} = process_info(self(), monitored_by),
        Controller ! {saved, self(), Name, [Pid || Pid <- Clients, has_port(Pid)]},
        receive
            continue -> nil
        end
    end,
    {Preparer, PM} = spawn_monitor(fun() ->
        Result = albedo_mcp:prepare_overlay(
            overlay(),
            <<>>,
            fun(_, _) -> none end,
            Save,
            self(),
            Runtime
        ),
        Controller ! {prepared, self(), Result},
        receive
            finish -> ok
        end
    end),
    try
        Clients1 = saved(Preparer, <<"a">>),
        1 = length(Clients1),
        Resources1 = resources(Clients1),
        case Mode of
            between_clients ->
                kill_wait(Preparer),
                assert_down(Resources1);
            _ ->
                Preparer ! continue,
                Clients2 = saved(Preparer, <<"b">>),
                Resources2 = resources(Clients2),
                true = length(Clients2) =:= 2,
                case Mode of
                    during_save ->
                        kill_wait(Preparer),
                        assert_down(Resources2);
                    runtime_during_save ->
                        kill_wait(Runtime),
                        assert_down(Resources2),
                        true = is_process_alive(Preparer);
                    _ ->
                        Preparer ! continue,
                        Handle =
                            receive
                                {prepared, Preparer, {ok, H}} -> H
                            after 10000 -> error(no_handle)
                            end,
                        #{servers := Servers, watcher := Watcher} = Handle,
                        Workers = [Watcher | [maps:get(connector, S) || S <- Servers]],
                        WorkerResources = resources(Workers),
                        Watcher ! {changed, <<"a">>},
                        Watcher ! {event, true, fun(_) -> Controller ! watcher_refreshed end},
                        {error, _} = albedo_mcp:adopt(#{servers => [], watcher => Watcher}),
                        receive
                            watcher_refreshed -> error(business_before_adoption)
                        after 0 -> ok
                        end,
                        case Mode of
                            runtime_before ->
                                kill_wait(Runtime);
                            before_adoption ->
                                {error, _} = albedo_mcp:adopt(albedo_mcp:closer(Handle)),
                                Preparer ! finish,
                                down(PM, Preparer);
                            runtime_after ->
                                Runtime ! {adopt, self(), albedo_mcp:closer(Handle)},
                                receive
                                    {adopted, {ok, nil}} -> ok
                                after 5000 -> error(no_adopt)
                                end,
                                receive
                                    watcher_refreshed -> ok
                                after 5000 -> error(queued_business_lost)
                                end,
                                Runtime ! {adopt, self(), albedo_mcp:closer(Handle)},
                                receive
                                    {adopted, {ok, nil}} -> ok
                                after 5000 -> error(no_duplicate_adopt)
                                end,
                                Preparer ! finish,
                                down(PM, Preparer),
                                kill_wait(Runtime)
                        end,
                        assert_down(WorkerResources),
                        assert_down(Resources2),
                        nil = albedo_mcp:close(Handle),
                        nil = albedo_mcp:close(Handle)
                end
        end
    after
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(PM, [flush])
    end.

saved(Preparer, Name) ->
    receive
        {saved, Preparer, Name, Clients} -> Clients
    after 10000 -> error({no_save, Name})
    end.

overlay() ->
    Python = unicode:characters_to_binary(os:find_executable("python3")),
    Script = filename:absname(<<"test/e2e/fake_mcp_server.py">>),
    iolist_to_binary(
        json:encode([
            #{
                <<"name">> => Name,
                <<"command">> => Python,
                <<"args">> => [Script],
                <<"env">> => []
            }
         || Name <- [<<"a">>, <<"b">>]
        ])
    ).

runtime() ->
    receive
        {adopt, Caller, Closer} ->
            Caller ! {adopted, albedo_mcp:adopt(Closer)},
            runtime()
    end.

%% Renaming and exporting the native module exposes its lifecycle receive
%% boundary without replacing the real MCP client or transport.
connector_attempts() ->
    {ok, Forms} = epp:parse_file("src/albedo/harness/extensions/mcp/albedo_mcp.erl", [], []),
    Renamed = patch(Forms),
    {ok, ?NATIVE, Code} = compile:forms(Renamed, [binary, export_all, nowarn_export_all]),
    {module, ?NATIVE} = code:load_binary(?NATIVE, "mcp-ownership-test", Code),
    try
        lists:foreach(fun attempt/1, [
            dial_crash, close_dial, close_refresh, stale_result, late_result, owner_close
        ]),
        lists:foreach(fun transfer_attempt/1, [accepted, rejected, exception, uncertain]),
        lists:foreach(fun interrupted_links/1, [first, second, transfer_failure]),
        lists:foreach(fun interrupted_discovery/1, [preparer, runtime]),
        true
    after
        code:purge(?NATIVE),
        code:delete(?NATIVE)
    end.

patch({attribute, L, module, _}) ->
    {attribute, L, module, ?NATIVE};
patch({call, L, {remote, R, {atom, A, ?CATALOGUE}, {atom, B, discover_guarded}}, Args}) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gate_discover}}, patch(Args)};
patch({call, L, {remote, R, {atom, A, ?CLIENT}, {atom, B, transfer}}, Args}) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gate_transfer}}, patch(Args)};
patch({call, L, {atom, A, link}, Args}) when length(Args) =:= 7 ->
    {call, L, {remote, L, {atom, L, ?MODULE}, {atom, A, gate_link}}, patch(Args)};
patch(Tuple) when is_tuple(Tuple) -> list_to_tuple([patch(Item) || Item <- tuple_to_list(Tuple)]);
patch(List) when is_list(List) -> [patch(Item) || Item <- List];
patch(Value) ->
    Value.

gate_discover(Name, Client, Timeout, Config) ->
    case get(mcp_discovery_controller) of
        undefined ->
            ok;
        Controller ->
            Controller ! {discovery_gate, self(), ?CLIENT:pid(Client)},
            receive
                continue -> ok
            end
    end,
    ?CATALOGUE:discover_guarded(Name, Client, Timeout, Config).

interrupted_discovery(Owner) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Preparer, PM} = spawn_monitor(fun() ->
        put(mcp_discovery_controller, Controller),
        ?NATIVE:prepare_overlay(
            overlay(),
            <<>>,
            fun(_, _) -> none end,
            fun(_, _, _) -> nil end,
            self(),
            Runtime
        )
    end),
    try
        First =
            receive
                {discovery_gate, Preparer, Client1} -> Client1
            after 10000 -> error(no_first_discovery)
            end,
        Preparer ! continue,
        Second =
            receive
                {discovery_gate, Preparer, Client2} -> Client2
            after 10000 -> error(no_second_discovery)
            end,
        Resources = resources([First, Second]),
        case Owner of
            preparer -> kill_wait(Preparer);
            runtime -> kill_wait(Runtime)
        end,
        assert_down(Resources),
        case Owner of
            runtime -> true = is_process_alive(Preparer);
            preparer -> ok
        end
    after
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(PM, [flush])
    end.

gate_link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners) ->
    case get(mcp_ownership_controller) of
        undefined ->
            ok;
        Controller ->
            Controller ! {link_gate, self(), Name, Watcher},
            receive
                continue -> ok
            end
    end,
    case {get(mcp_fail_link), Name} of
        {true, <<"b">>} -> error(connector_transfer_failed);
        _ -> ?NATIVE:link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners)
    end.

interrupted_links(Stage) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    Save = fun(_, _, _) ->
        {monitored_by, Monitoring} = process_info(self(), monitored_by),
        Controller ! {cold_clients, self(), [Pid || Pid <- Monitoring, has_port(Pid)]},
        nil
    end,
    {Preparer, PM} = spawn_monitor(fun() ->
        put(mcp_ownership_controller, Controller),
        put(mcp_fail_link, Stage =:= transfer_failure),
        Result = ?NATIVE:prepare_overlay(
            overlay(), <<>>, fun(_, _) -> none end, Save, self(), Runtime
        ),
        case Stage of
            transfer_failure ->
                Controller ! {link_failure_result, self(), Result},
                receive
                    finish -> ok
                end;
            _ ->
                ok
        end
    end),
    try
        receive
            {cold_clients, Preparer, [_]} -> ok
        after 10000 -> error(no_first_client)
        end,
        Clients =
            receive
                {cold_clients, Preparer, Values} -> Values
            after 10000 -> error(no_second_client)
            end,
        2 = length(Clients),
        ClientResources = resources(Clients),
        receive
            {link_gate, Preparer, <<"a">>, _} -> ok
        after 5000 -> error(no_watcher_gate)
        end,
        case Stage of
            first ->
                ok;
            _ ->
                Preparer ! continue,
                receive
                    {link_gate, Preparer, <<"b">>, _} -> ok
                after 5000 -> error(no_connector_gate)
                end
        end,
        {monitored_by, Monitoring} = process_info(Preparer, monitored_by),
        Workers = [Pid || Pid <- Monitoring, Pid =/= Controller, not lists:member(Pid, Clients)],
        Expected =
            case Stage of
                first -> 1;
                _ -> 2
            end,
        Expected = length(Workers),
        WorkerResources = resources(Workers),
        case Stage of
            transfer_failure ->
                Preparer ! continue,
                receive
                    {link_failure_result, Preparer, {error, _}} -> ok
                after 10000 -> error(no_link_failure)
                end,
                true = is_process_alive(Preparer),
                true = is_process_alive(Runtime);
            _ ->
                kill_wait(Preparer)
        end,
        assert_down(WorkerResources),
        assert_down(ClientResources)
    after
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(PM, [flush])
    end.

attempt(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Connector, CM} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Save = fun(_, _, _) ->
            Controller ! {blocked, self()},
            receive
                continue -> Controller ! callback_after_stop
            end
        end,
        Lifetime = #{
            preparer => none,
            runtime => Runtime,
            runtime_monitor => monitor(process, Runtime)
        },
        Base = #{
            name => <<"a">>,
            config => server_config(),
            secrets => #{},
            watcher => Controller,
            known => {{[], #{}}, <<>>, Save},
            policy => ?CONNECTOR:adopt(?CONNECTOR:new()),
            lifetime => Lifetime
        },
        case Mode of
            RefreshMode when RefreshMode =:= close_refresh; RefreshMode =:= owner_close ->
                {ok, Server} = ?NATIVE:open_server_with_secrets(<<"a">>, server_config(), #{}),
                State = ?NATIVE:refresh(?NATIVE:held(Base, Server)),
                {refreshing, _, {Worker, _}, _} = ?CONNECTOR:refresh_attempt(
                    maps:get(policy, State)
                ),
                Controller ! {connector, self(), Worker},
                ?NATIVE:connector(State);
            LateMode when LateMode =:= stale_result; LateMode =:= late_result ->
                {ok, Server} = real_server(self()),
                Controller ! {stale_server, Server},
                %% This worker stays blocked so close also proves cancellation.
                {Worker, Monitor} = spawn_opt(
                    fun() ->
                        Controller ! {blocked, self()},
                        receive
                            continue -> ok
                        end
                    end,
                    [link, monitor]
                ),
                Controller ! {connector, self(), Worker},
                ?NATIVE:connector(Base#{
                    policy := ?CONNECTOR:dial_started(
                        maps:get(policy, Base), make_ref(), {Worker, Monitor}
                    )
                });
            _ ->
                State = ?NATIVE:dial(Base, {check, {[], #{}}, <<>>, Save}),
                {some, {_, {Worker, _}}} = ?CONNECTOR:dial_attempt(maps:get(policy, State)),
                Controller ! {connector, self(), Worker},
                ?NATIVE:connector(State)
        end
    end),
    receive
        {connector, Connector, Worker} ->
            WorkerResources = resources([Worker]),
            receive
                {blocked, Worker} -> ok
            after 10000 -> error(not_blocked)
            end,
            {monitored_by, ConnectorMonitors} = process_info(Connector, monitored_by),
            {monitored_by, DialMonitors} = process_info(Worker, monitored_by),
            Clients = lists:usort([Pid || Pid <- ConnectorMonitors ++ DialMonitors, has_port(Pid)]),
            1 = length(Clients),
            ClientResources = resources(Clients),
            try
                case Mode of
                    dial_crash ->
                        Alias = monitor(process, Connector, [{alias, reply_demonitor}]),
                        Connector ! {client, Alias},
                        %% Same-sender barrier proves the waiter was queued first.
                        Connector ! {adopt, Runtime, self()},
                        receive
                            {_, {ok, nil}} -> ok
                        after 5000 -> error(no_barrier)
                        end,
                        kill_wait(Worker),
                        receive
                            {Alias, unavailable} -> ok
                        after 5000 -> error(waiter_hung)
                        end,
                        demonitor(Alias, [flush]),
                        assert_down(ClientResources),
                        true = is_process_alive(Connector),
                        Retry = monitor(process, Connector, [{alias, reply_demonitor}]),
                        Connector ! {client, Retry},
                        Fresh =
                            receive
                                {Retry, {ok, Connected}} -> Connected
                            after 10000 -> error(redial_failed)
                            end,
                        demonitor(Retry, [flush]),
                        try
                            {ok, _} = ?CLIENT:request(
                                maps:get(client, Fresh), <<"tools/list">>, <<"{}">>, 5000
                            )
                        after
                            ?NATIVE:close_client(Fresh)
                        end,
                        Connector ! stop;
                    stale_result ->
                        %% A result for another attempt must close this exact client.
                        Server =
                            receive
                                {stale_server, Value} -> Value
                            after 5000 -> error(no_stale_client)
                            end,
                        Connector ! {dialled, make_ref(), {ok, Server}},
                        assert_down(ClientResources),
                        Connector ! stop;
                    late_result ->
                        Connector ! stop,
                        Server =
                            receive
                                {stale_server, Value} -> Value
                            after 5000 -> error(no_late_client)
                            end,
                        Connector ! {dialled, make_ref(), {ok, Server}};
                    owner_close ->
                        exit(Runtime, kill),
                        nil = albedo_mcp:close(#{
                            servers => [#{connector => Connector}], watcher => Connector
                        });
                    _ ->
                        Connector ! stop
                end,
                down(CM, Connector),
                assert_down(WorkerResources),
                case Mode of
                    Done when Done =:= stale_result; Done =:= dial_crash -> ok;
                    _ -> assert_down(ClientResources)
                end,
                Worker ! continue,
                receive
                    callback_after_stop -> error(callback_survived)
                after 0 -> ok
                end,
                nil = albedo_mcp:close(#{
                    servers => [#{connector => Connector}], watcher => Connector
                })
            after
                kill_wait(Connector),
                kill_wait(Worker),
                [kill_wait(Pid) || Pid <- Clients],
                kill_wait(Runtime),
                demonitor(CM, [flush])
            end
    after 10000 ->
        kill_wait(Connector),
        kill_wait(Runtime),
        error(no_connector)
    end.

%% Hold the native transfer boundary while the attempt still owns a real
%% client. Refusal and exceptions must both close it and settle queued calls.
gate_transfer(Client, Owner) ->
    case get(mcp_transfer_gate) of
        undefined ->
            ?CLIENT:transfer(Client, Owner);
        {Controller, Mode} ->
            Controller ! {transfer_gate, self()},
            receive
                continue -> ok
            end,
            case Mode of
                accepted ->
                    ?CLIENT:transfer(Client, Owner);
                rejected ->
                    {error, nil};
                exception ->
                    {ok, nil} = ?CLIENT:transfer(Client, Owner),
                    error(transfer_reply_failed);
                uncertain ->
                    {ok, nil} = ?CLIENT:transfer(Client, Owner),
                    {error, nil}
            end
    end.

transfer_attempt(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Connector, CM} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        put(mcp_transfer_gate, {Controller, Mode}),
        Self = self(),
        Attempt = make_ref(),
        {Worker, Monitor} = spawn_opt(
            fun() ->
                {ok, Server} = real_server(self()),
                Controller ! {transfer_server, Self, self(), Server},
                receive
                    continue -> ok
                end,
                Self ! {dialled, Attempt, {ok, Server}},
                receive
                    {dial_accepted, Attempt} -> ok
                end
            end,
            [link, monitor]
        ),
        Policy = ?CONNECTOR:dial_started(
            ?CONNECTOR:adopt(?CONNECTOR:new()),
            Attempt,
            {Worker, Monitor}
        ),
        ?NATIVE:connector(#{
            policy => Policy,
            lifetime => #{
                preparer => none,
                runtime => Runtime,
                runtime_monitor => monitor(process, Runtime)
            }
        })
    end),
    try
        {Worker, Server} =
            receive
                {transfer_server, Connector, W, S} -> {W, S}
            after 10000 -> error(no_transfer_server)
            end,
        WorkerResources = resources([Worker]),
        ClientResources = resources([maps:get(pid, Server)]),
        Alias = monitor(process, Connector, [{alias, reply_demonitor}]),
        try
            Connector ! {client, Alias},
            Connector ! {adopt, Runtime, self()},
            receive
                {_, {ok, nil}} -> ok
            after 5000 -> error(no_waiter_barrier)
            end,
            Worker ! continue,
            receive
                {transfer_gate, Connector} -> ok
            after 5000 -> error(no_transfer_gate)
            end,
            true = is_process_alive(Worker),
            true = is_process_alive(maps:get(pid, Server)),
            receive
                {Alias, _} -> error(published_before_transfer)
            after 0 -> ok
            end,
            Connector ! continue,
            Answer =
                receive
                    {Alias, Value} -> Value
                after 5000 -> error(no_transfer_answer)
                end,
            case Mode of
                accepted ->
                    {ok, Server} = Answer,
                    assert_down(WorkerResources),
                    true = is_process_alive(maps:get(pid, Server)),
                    {ok, _} = ?CLIENT:request(
                        maps:get(client, Server),
                        <<"tools/list">>,
                        <<"{}">>,
                        5000
                    );
                _ ->
                    unavailable = Answer,
                    assert_down(WorkerResources),
                    assert_down(ClientResources)
            end,
            Connector ! stop,
            down(CM, Connector),
            case Mode of
                accepted -> assert_down(ClientResources);
                _ -> ok
            end
        after
            demonitor(Alias, [flush]),
            kill_wait(Worker),
            ?NATIVE:close_client(Server)
        end
    after
        kill_wait(Connector),
        kill_wait(Runtime),
        demonitor(CM, [flush])
    end.

server_config() ->
    #{
        <<"type">> => <<"stdio">>,
        <<"command">> => unicode:characters_to_binary(os:find_executable("python3")),
        <<"args">> => [filename:absname(<<"test/e2e/fake_mcp_server.py">>)],
        <<"startupTimeoutMs">> => 5000,
        <<"callTimeoutMs">> => 5000
    }.

real_server(Owner) ->
    Python = unicode:characters_to_binary(os:find_executable("python3")),
    Script = filename:absname(<<"test/e2e/fake_mcp_server.py">>),
    {ok, Client} = ?CLIENT:start({stdio, Python, [Script], []}, 5000, Owner),
    {ok, #{client => Client, pid => ?CLIENT:pid(Client)}}.

has_port(Pid) ->
    case process_info(Pid, links) of
        {links, Links} -> lists:any(fun is_port/1, Links);
        undefined -> false
    end.

resources(Pids) ->
    lists:append([
        begin
            Ports =
                case process_info(Pid, links) of
                    {links, Links} -> [Port || Port <- Links, is_port(Port)];
                    undefined -> []
                end,
            [
                {process, Pid, monitor(process, Pid)}
                | [{port, Port, monitor(port, Port)} || Port <- Ports]
            ]
        end
     || Pid <- Pids
    ]).

assert_down(Resources) ->
    lists:foreach(
        fun({Kind, Resource, Monitor}) ->
            receive
                {'DOWN', Monitor, Kind, Resource, _} -> ok
            after 5000 -> error({resource_survived, Kind, Resource})
            end,
            case Kind of
                process -> false = is_process_alive(Resource);
                port -> undefined = erlang:port_info(Resource)
            end
        end,
        Resources
    ).

down(Monitor, Pid) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 10000 -> error({process_survived, Pid})
    end.

kill_wait(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    down(Monitor, Pid).
