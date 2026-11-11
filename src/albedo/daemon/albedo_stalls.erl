%% Names the process behind a stall. The VM allows one system monitor; this one
%% reports long garbage collections, long schedules, very large heaps and busy
%% ports, at most Max lines per window, then says how many it left out as the
%% window closes. Its mailbox
%% is bounded: a burst is counted and dropped, never queued without limit.
-module(albedo_stalls).
-export([start/0, start/1]).

-define(WINDOW_MS, 10000).
-define(MAX_LINES, 10).
-define(MAX_QUEUE, 100).

start() -> start(#{}).

%% Options: long_gc and long_schedule in ms, large_heap in words, busy_port
%% (default true), max_lines per window of window_ms, report/1 for each line,
%% and name (the registered name, `undefined` for none). Returns
%% once the monitor is installed, so nothing after it goes unwatched.
start(Options) ->
    Name = maps:get(name, Options, ?MODULE),
    case Name =/= undefined andalso whereis(Name) of
        Pid when is_pid(Pid) -> Pid;
        _ ->
            Parent = self(),
            Pid = spawn(fun() -> init(Parent, Options) end),
            Name =:= undefined orelse register(Name, Pid),
            receive
                {Pid, watching} -> Pid
            end
    end.

init(Parent, Options) ->
    erlang:system_monitor(self(), [
        {long_gc, maps:get(long_gc, Options, 250)},
        {long_schedule, maps:get(long_schedule, Options, 250)},
        {large_heap, maps:get(large_heap, Options, 4 * 1024 * 1024)}
        | [busy_port || maps:get(busy_port, Options, true)]
    ]),
    Parent ! {self(), watching},
    Report = maps:get(report, Options, fun log/1),
    Limit =
        {Report, maps:get(max_lines, Options, ?MAX_LINES),
            maps:get(window_ms, Options, ?WINDOW_MS)},
    loop(Limit, erlang:monotonic_time(millisecond), 0, 0).

loop({Report, Max, Window} = Limit, Since, Lines, Dropped) ->
    receive
        {monitor, Pid, Kind, Info} ->
            Now = erlang:monotonic_time(millisecond),
            {Since1, Lines1, Dropped1} = window(Limit, Now, Since, Lines, Dropped),
            Overloaded = element(2, process_info(self(), message_queue_len)) > ?MAX_QUEUE,
            case Lines1 < Max andalso not Overloaded of
                true ->
                    Report(describe(Pid, Kind, Info)),
                    loop(Limit, Since1, Lines1 + 1, Dropped1);
                false ->
                    %% The first drop arms the window's close, which reports the
                    %% count even if no stall follows.
                    Dropped1 =:= 0 andalso
                        erlang:send_after(max(0, Since1 + Window - Now), self(), {closed, Since1}),
                    loop(Limit, Since1, Lines1, Dropped1 + 1)
            end;
        {closed, Since} ->
            {Since1, Lines1, Dropped1} =
                window(Limit, Since + Window, Since, Lines, Dropped),
            loop(Limit, Since1, Lines1, Dropped1);
        {closed, _Earlier} ->
            loop(Limit, Since, Lines, Dropped)
    end.

%% A new window reports what the last one left out.
window({Report, _, Window}, Now, Since, _Lines, Dropped) when Now - Since >= Window ->
    Dropped > 0 andalso Report(io_lib:format("stall: ~b more events left out", [Dropped])),
    {Now, 0, 0};
window(_, _, Since, Lines, Dropped) ->
    {Since, Lines, Dropped}.

describe(Pid, Kind, Info) when is_pid(Pid) ->
    io_lib:format("stall: ~s ~s in ~s", [Kind, summary(Kind, Info), name(Pid)]);
describe(Port, Kind, Info) ->
    io_lib:format("stall: ~s ~s on ~p", [Kind, summary(Kind, Info), Port]).

summary(long_gc, Info) ->
    io_lib:format("~b ms", [proplists:get_value(timeout, Info, 0)]);
summary(long_schedule, Info) when is_list(Info) ->
    io_lib:format("~b ms", [proplists:get_value(timeout, Info, 0)]);
summary(large_heap, Info) ->
    io_lib:format("~b words", [proplists:get_value(heap_size, Info, 0)]);
summary(_, _) ->
    "".

%% The label a process gave itself, else its registered name or initial call.
name(Pid) ->
    case proc_lib:get_label(Pid) of
        undefined ->
            case process_info(Pid, [registered_name, initial_call]) of
                [{registered_name, N}, _] when N =/= [] -> io_lib:format("~p", [N]);
                [_, {initial_call, MFA}] -> io_lib:format("~p", [MFA]);
                undefined -> "an exited process"
            end;
        Label ->
            io_lib:format("~0p", [Label])
    end.

log(Line) -> logger:warning("~s", [Line]).
