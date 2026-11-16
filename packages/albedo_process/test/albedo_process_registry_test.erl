%% Concurrent table creation and the detached owner's lifetime cannot be
%% controlled through Gleam. Trace creators to catch idle losing owners.
%% A registry handle is the Gleam record {registry, Table}.
-module(albedo_process_registry_test).
-include_lib("eunit/include/eunit.hrl").
-define(REGISTRY, 'albedo_process@registry').

concurrent_registration_test() ->
    Table = albedo_process_registry_concurrency_test,
    Registry = ?REGISTRY:new(Table),
    Parent = self(),
    Workers = [
        spawn_monitor(fun() ->
            receive
                start -> ok
            end,
            nil = ?REGISTRY:register(Registry, Id, Id),
            Parent ! {registered, Id}
        end)
     || Id <- lists:seq(1, 64)
    ],
    try
        [erlang:trace(Pid, true, [procs, set_on_spawn, {tracer, Parent}]) || {Pid, _} <- Workers],
        [Pid ! start || {Pid, _} <- Workers],
        [
            receive
                {registered, Id} -> ok
            after 5000 -> error({registration_stalled, Id})
            end
         || Id <- lists:seq(1, 64)
        ],
        [
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            after 5000 -> error({worker_stalled, Pid})
            end
         || {Pid, Ref} <- Workers
        ],
        Owner = ets:info(Table, owner),
        ?assert(is_process_alive(Owner)),
        [?assertEqual({ok, Id}, ?REGISTRY:lookup(Registry, Id)) || Id <- lists:seq(1, 64)],
        Delivered = erlang:trace_delivered(all),
        Creators = creators(Delivered, []),
        ?assert(lists:member(Owner, Creators)),
        [wait_for_exit(Pid) || Pid <- Creators, Pid =/= Owner],
        %% Reuse is independent of the original registering processes.
        nil = ?REGISTRY:register(Registry, reused, value),
        ?assertEqual(Owner, ets:info(Table, owner)),
        ?assertEqual({ok, value}, ?REGISTRY:lookup(Registry, reused))
    after
        [exit(Pid, kill) || {Pid, _} <- Workers, is_process_alive(Pid)],
        kill_owner(Table)
    end.

%% A killed owner takes its entries; the next register creates the table.
owner_death_test() ->
    Table = albedo_process_registry_owner_test,
    Registry = ?REGISTRY:new(Table),
    nil = ?REGISTRY:register(Registry, key, first),
    kill_owner(Table),
    ?assertEqual({error, nil}, ?REGISTRY:lookup(Registry, key)),
    nil = ?REGISTRY:forget(Registry, key),
    nil = ?REGISTRY:register(Registry, key, second),
    ?assertEqual({ok, second}, ?REGISTRY:lookup(Registry, key)),
    kill_owner(Table).

creators(Delivered, Acc) ->
    receive
        {trace, _, spawn, Child, _} -> creators(Delivered, [Child | Acc]);
        {trace, _, _, _} -> creators(Delivered, Acc);
        {trace_delivered, all, Delivered} -> Acc
    after 5000 -> error(trace_delivery_stalled)
    end.

wait_for_exit(Pid) ->
    Ref = monitor(process, Pid),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> error({losing_creator_alive, Pid})
    end.

kill_owner(Table) ->
    case ets:info(Table, owner) of
        undefined ->
            ok;
        Owner ->
            Ref = monitor(process, Owner),
            exit(Owner, kill),
            receive
                {'DOWN', Ref, process, Owner, _} -> ok
            after 5000 -> error(owner_stop_stalled)
            end
    end.
