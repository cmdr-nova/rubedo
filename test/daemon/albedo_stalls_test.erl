%% The VM's one system monitor cannot be driven through the HTTP API: this
%% proves a stall names its labelled process and a burst stays bounded.
-module(albedo_stalls_test).
-include_lib("eunit/include/eunit.hrl").

names_the_process_with_a_large_heap_test() ->
    Previous = erlang:system_monitor(),
    Parent = self(),
    %% Only the fixture's heap passes this bound; long schedules and
    %% collections and busy ports are off, and the budget is unbounded, so
    %% other tests' events on a loaded machine cannot crowd the fixture out.
    Monitor = albedo_stalls:start(#{name => undefined, large_heap => 3000000,
        long_gc => 3600000, long_schedule => 3600000, busy_port => false,
        max_lines => 1000000,
        report => fun(Line) -> Parent ! {stall, lists:flatten(Line)} end}),
    try
        spawn(fun() ->
            proc_lib:set_label({albedo_session, <<"stalled-fixture">>}),
            Big = lists:seq(1, 2000000),
            erlang:garbage_collect(),
            _ = length(Big)
        end),
        Line = await(<<"stalled-fixture">>),
        ?assertMatch({_, _}, binary:match(list_to_binary(Line), <<"large_heap">>))
    after
        exit(Monitor, kill),
        restore(Previous)
    end.

a_burst_is_limited_to_the_window_budget_test() ->
    Previous = erlang:system_monitor(),
    Parent = self(),
    Monitor = albedo_stalls:start(#{name => undefined, large_heap => 10000,
        report => fun(Line) -> Parent ! {stall, lists:flatten(Line)} end}),
    try
        [spawn(fun() -> _ = length(lists:seq(1, 200000)), erlang:garbage_collect() end)
         || _ <- lists:seq(1, 60)],
        timer:sleep(1500),
        ?assert(count() =< 10)
    after
        exit(Monitor, kill),
        restore(Previous)
    end.

%% Other tests' processes are heard too; skip lines that name someone else.
await(Needle) ->
    receive
        {stall, Line} ->
            case binary:match(list_to_binary(Line), Needle) of
                nomatch -> await(Needle);
                _ -> Line
            end
    after 10000 -> error(no_stall_reported)
    end.

count() -> count(0).
count(N) -> receive {stall, _} -> count(N + 1) after 0 -> N end.

restore(undefined) -> erlang:system_monitor(undefined);
restore({Pid, Options}) -> erlang:system_monitor(Pid, Options).
