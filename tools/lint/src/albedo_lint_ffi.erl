-module(albedo_lint_ffi).
-export([finally/2, pmap/2]).

finally(Body, Cleanup) ->
    try
        Body()
    after
        Cleanup()
    end.

%% Runs Fun over Items with at most schedulers_online() concurrent workers,
%% preserving order and re-raising any worker exception with its original
%% stacktrace instead of rpc:pmap's opaque badrpc exit.
pmap(_Fun, []) ->
    [];
pmap(Fun, [Single]) ->
    [Fun(Single)];
pmap(Fun, Items) ->
    Limit = max(1, erlang:system_info(schedulers_online)),
    Indexed = lists:zip(lists:seq(1, length(Items)), Items),
    pmap_loop(Fun, Limit, Indexed, #{}, #{}).

pmap_loop(Fun, Limit, [{Idx, Item} | Rest], Active, Results) when
    map_size(Active) < Limit
->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        try
            Value = Fun(Item),
            Parent ! {Ref, ok, Value}
        catch
            Class:Reason:Stack ->
                Parent ! {Ref, error, Class, Reason, Stack}
        end
    end),
    pmap_loop(Fun, Limit, Rest, Active#{MonRef => {Idx, Pid, Ref}}, Results);
pmap_loop(_Fun, _Limit, [], Active, Results) when map_size(Active) =:= 0 ->
    [maps:get(I, Results) || I <- lists:seq(1, map_size(Results))];
pmap_loop(Fun, Limit, Pending, Active, Results) ->
    receive
        {'DOWN', MonRef, process, _Pid, normal} ->
            case maps:take(MonRef, Active) of
                {{Idx, _WorkerPid, Ref}, NextActive} ->
                    receive
                        {Ref, ok, Value} ->
                            pmap_loop(Fun, Limit, Pending, NextActive, Results#{Idx => Value});
                        {Ref, error, Class, Reason, Stack} ->
                            stop_workers(NextActive),
                            erlang:raise(Class, Reason, Stack)
                    end;
                error ->
                    pmap_loop(Fun, Limit, Pending, Active, Results)
            end;
        {'DOWN', MonRef, process, _Pid, Reason} ->
            case maps:take(MonRef, Active) of
                {{_Idx, _WorkerPid, _Ref}, NextActive} ->
                    stop_workers(NextActive),
                    erlang:error({worker_crashed, Reason});
                error ->
                    pmap_loop(Fun, Limit, Pending, Active, Results)
            end
    end.

stop_workers(Active) ->
    maps:foreach(
        fun(MonRef, {_Idx, Pid, _Ref}) ->
            erlang:demonitor(MonRef, [flush]),
            exit(Pid, kill)
        end,
        Active
    ).
