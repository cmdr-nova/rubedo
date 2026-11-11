-module(albedo_mcp_ownership_test_support).
-export([cold_ownership/0, connector_attempts/0, gate_link/7, gate_discover/1]).
-define(CLIENT, 'albedo@harness@extensions@mcp@client').
-define(NATIVE, albedo_mcp_ownership_copy).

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
        lists:foreach(fun interrupted_links/1, [first, second]),
        lists:foreach(fun interrupted_discovery/1, [preparer, runtime]),
        true
    after
        code:purge(?NATIVE),
        code:delete(?NATIVE)
    end.

patch({attribute, L, module, _}) ->
    {attribute, L, module, ?NATIVE};
patch({call, L, {remote, R, {atom, A, albedo_mcp_catalogue}, {atom, B, discover}}, Args}) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gate_discover}}, patch(Args)};
patch({call, L, {atom, A, link}, Args}) when length(Args) =:= 7 ->
    {call, L, {remote, L, {atom, L, ?MODULE}, {atom, A, gate_link}}, patch(Args)};
patch(Tuple) when is_tuple(Tuple) -> list_to_tuple([patch(Item) || Item <- tuple_to_list(Tuple)]);
patch(List) when is_list(List) -> [patch(Item) || Item <- List];
patch(Value) ->
    Value.

gate_discover(Server) ->
    case get(mcp_discovery_controller) of
        undefined ->
            ok;
        Controller ->
            Controller ! {discovery_gate, self(), maps:get(pid, Server)},
            receive
                continue -> ok
            end
    end,
    albedo_mcp_catalogue:discover(Server).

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
    ?NATIVE:link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners).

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
        ?NATIVE:prepare_overlay(overlay(), <<>>, fun(_, _) -> none end, Save, self(), Runtime)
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
            second ->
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
                second -> 2
            end,
        Expected = length(Workers),
        WorkerResources = resources(Workers),
        kill_wait(Preparer),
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
            client => none,
            waiters => [],
            dialler => none,
            refresh => idle,
            lifetime => Lifetime
        },
        case Mode of
            RefreshMode when RefreshMode =:= close_refresh; RefreshMode =:= owner_close ->
                {ok, Server} = ?NATIVE:open_server_with_secrets(<<"a">>, server_config(), #{}),
                State = ?NATIVE:refresh(?NATIVE:held(Base, Server)),
                {_, Worker, _, _} = maps:get(refresh, State),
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
                ?NATIVE:connector(Base#{dialler := {make_ref(), Worker, Monitor}});
            _ ->
                State = ?NATIVE:dial(Base, {check, {[], #{}}, <<>>, Save}),
                {_, Worker, _} = maps:get(dialler, State),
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
