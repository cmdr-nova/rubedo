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
    Monitor = start(#{
        large_heap => 3000000,
        long_gc => 3600000,
        long_schedule => 3600000,
        busy_port => false,
        max_lines => 1000000,
        report => fun(Line) ->
            Parent ! {stall, unicode:characters_to_list(Line)},
            nil
        end
    }),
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

%% Lines are tagged with this monitor's ref: the module's tests share one
%% process, so the first test's monitor may still have lines in its mailbox.
a_burst_is_limited_to_the_window_budget_test() ->
    Previous = erlang:system_monitor(),
    Parent = self(),
    Ref = make_ref(),
    Monitor = start(#{
        large_heap => 10000,
        window_ms => 1000,
        report => fun(Line) ->
            Parent ! {Ref, unicode:characters_to_list(Line)},
            nil
        end
    }),
    try
        [
            spawn(fun() ->
                _ = length(lists:seq(1, 200000)),
                erlang:garbage_collect()
            end)
         || _ <- lists:seq(1, 60)
        ],
        ?assert(until_left_out(Ref, 0) =< 10)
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

%% The lines a window reported, up to the count it left out as it closed.
until_left_out(Ref, N) ->
    receive
        {Ref, Line} ->
            case string:find(Line, "left out") of
                nomatch -> until_left_out(Ref, N + 1);
                _ -> N
            end
    end.

%% An unregistered monitor: the stalls defaults with these fields replaced.
start(Overrides) ->
    {options, LongGc, LongSchedule, LargeHeap, BusyPort, MaxLines, WindowMs, Report, _} =
        'albedo@observation@stalls':defaults(),
    Get = fun(Key, Default) -> maps:get(Key, Overrides, Default) end,
    'albedo@observation@stalls':start(
        {options, Get(long_gc, LongGc), Get(long_schedule, LongSchedule),
            Get(large_heap, LargeHeap), Get(busy_port, BusyPort), Get(max_lines, MaxLines),
            Get(window_ms, WindowMs), Get(report, Report), none}
    ).

restore(undefined) -> erlang:system_monitor(undefined);
restore({Pid, Options}) -> erlang:system_monitor(Pid, Options).
