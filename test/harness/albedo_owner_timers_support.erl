%% Drives a kernel port owner's loop with a hand-built state, to send it timer
%% messages no live kernel can be made to send at a chosen moment.
-module(albedo_owner_timers_support).
-export([stale_reattach_is_ignored/0, stale_backstop_kill_is_ignored/0]).

%% The least state the loop reads while it only waits: detached from its
%% kernel, nothing running, and a link that reports when it is told to orphan.
state(Test, Overrides) ->
    Link =
        {link, fun(_, _, _, _) -> ok end, fun(_) -> ok end, fun() -> [] end, fun(_) -> fresh end,
            fun(_, _, _, _) -> ok end, fun(_) -> ok end, fun() -> ok end, fun(_) -> ok end,
            fun() ->
                Test ! orphaned,
                ok
            end,
            fun(_) -> ok end},
    maps:merge(
        #{
            port => none,
            active => none,
            running => #{},
            started => #{},
            cells => 0,
            busy => false,
            probe_timer => none,
            remote => none,
            kernel => <<"timers">>,
            owner => Test,
            link => Link,
            stale => none,
            events => [],
            retries => 40,
            reattach => none,
            groups => #{}
        },
        Overrides
    ).

%% Every message before this answer has been handled, or the owner is gone.
barrier(Owner) ->
    Ref = make_ref(),
    Monitor = monitor(process, Owner),
    Owner ! {call, self(), Ref, stale},
    receive
        {Ref, _} ->
            demonitor(Monitor, [flush]),
            alive;
        {'DOWN', Monitor, process, Owner, _} ->
            gone
    after 2000 ->
        demonitor(Monitor, [flush]),
        silent
    end.

orphaned() ->
    receive
        orphaned -> true
    after 0 -> false
    end.

%% With every try spent, a reattach that fires is the one that gives the
%% kernel up. Only the timer the owner armed may do that.
stale_reattach_is_ignored() ->
    Token = make_ref(),
    Owner = spawn(albedo_python, loop, [state(self(), #{reattach => Token})]),
    Owner ! reattach,
    Owner ! {reattach, make_ref()},
    Ignored = barrier(Owner) =:= alive andalso not orphaned(),
    Owner ! {reattach, Token},
    Honoured = barrier(Owner) =:= gone andalso orphaned(),
    exit(Owner, kill),
    {Ignored, Honoured}.

%% A kill timer armed for a cell that has since been backgrounded again must
%% not end the kernel the second time round.
stale_backstop_kill_is_ignored() ->
    Cell = #{
        timeout => 1000,
        at => 0,
        summary => <<>>,
        durable => false,
        synthesized => false,
        timer => make_ref()
    },
    Owner = spawn(albedo_python, loop, [state(self(), #{running => #{<<"cell">> => Cell}})]),
    Owner ! {backstop_kill, <<"cell">>},
    Owner ! {backstop_kill, <<"cell">>, make_ref()},
    Result = barrier(Owner),
    exit(Owner, kill),
    Result =:= alive.
