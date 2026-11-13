%% Drives albedo_python's call/reply/execute paths with failing link persistence
%% to verify duplicate external effects and false outbox sequence advancement
%% cannot happen across storage failures and reconnects.
-module(albedo_kernel_link_persistence_support).
-export([
    failed_claim_does_not_execute_host_call/0,
    failed_reply_persistence_does_not_advance_out_or_rerun_effect/0,
    failed_execute_persistence_returns_error_without_advancing_out/0
]).

base_state(Test, Link, Host) ->
    #{
        port => none,
        active => none,
        running => #{},
        started => #{},
        cells => 0,
        busy => false,
        probe_timer => none,
        remote => none,
        kernel => <<"k1">>,
        owner => Test,
        link => Link,
        host => Host,
        calls => #{},
        in => 0,
        out => 0,
        acked => 0,
        kack => 0,
        kdropped => 0,
        stale => none,
        events => [],
        retries => 0,
        reattach => none,
        groups => #{}
    }.

failed_claim_does_not_execute_host_call() ->
    Test = self(),
    Link = {
        link,
        fun(_, _, _, _) -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> [] end,
        fun(_) -> unavailable end,
        fun(_, _, _, _) -> {error, <<"disk full">>} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end
    },
    Host = fun(_Method, _Args) ->
        Test ! external_effect,
        <<"{\"ok\":true}">>
    end,
    S0 = base_state(Test, Link, Host),
    CallFrame = #{
        <<"type">> => <<"call">>,
        <<"id">> => <<"c1">>,
        <<"method">> => <<"mcp.ping">>,
        <<"args">> => #{}
    },
    S1 = albedo_python:handle_frame(CallFrame, S0),
    0 = maps:get(out, S1),
    0 = drain_effects(0),
    nil.

failed_reply_persistence_does_not_advance_out_or_rerun_effect() ->
    Test = self(),
    FailLink = {
        link,
        fun(_, _, _, _) -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> [] end,
        fun(_) -> fresh end,
        fun(_, _, _, _) -> {error, <<"disk full">>} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end
    },
    Host = fun(_Method, _Args) ->
        Test ! external_effect,
        <<"{\"ok\":true}">>
    end,
    Owner = spawn(fun() ->
        albedo_python:loop(base_state(Test, FailLink, Host))
    end),
    CallFrame = #{
        <<"type">> => <<"call">>,
        <<"id">> => <<"c1">>,
        <<"method">> => <<"mcp.ping">>,
        <<"args">> => #{}
    },
    %% Simulate inbound call frame arriving at the port owner.
    S0 = base_state(Test, FailLink, Host),
    S1 = albedo_python:handle_frame(CallFrame, S0),
    %% Wait for the spawned host_call to reply, then process host_reply under failing link.
    ReplyMsg =
        receive
            {host_reply, <<"c1">>, R} -> R
        after 2000 ->
            error(host_call_timed_out)
        end,
    S2 = albedo_python:host_reply(<<"c1">>, ReplyMsg, S1),
    0 = maps:get(out, S2),
    false = maps:is_key(<<"c1">>, maps:get(calls, S2)),
    %% Reconnect/replay after storage recovers: ledger has no reply_seq -> unknown.
    RecoverLink = setelement(5, setelement(6, FailLink, fun(_, _, _, _) -> {ok, nil} end), fun(_) ->
        unknown
    end),
    S3 = albedo_python:handle_frame(CallFrame, S2#{link => RecoverLink}),
    1 = maps:get(out, S3),
    1 = drain_effects(0),
    exit(Owner, kill),
    nil.

failed_execute_persistence_returns_error_without_advancing_out() ->
    Test = self(),
    Link = {
        link,
        fun(_, _, _, _) -> {error, <<"disk full">>} end,
        fun(_) -> nil end,
        fun() -> [] end,
        fun(_) -> fresh end,
        fun(_, _, _, _) -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end,
        fun() -> {ok, nil} end,
        fun(_) -> nil end
    },
    Host = fun(_, _) -> <<"{\"ok\":true}">> end,
    Owner = spawn(albedo_python, loop, [base_state(Test, Link, Host)]),
    Ref = make_ref(),
    Owner ! {call, self(), Ref, {execute, <<"cell-1">>, <<"{\"code\":\"1\"}">>, 5000, none}},
    {error, <<"kernel ledger persistence failed: disk full">>} =
        receive
            {Ref, Result} -> Result
        after 2000 ->
            error(execute_timed_out)
        end,
    exit(Owner, kill),
    nil.

drain_effects(Count) ->
    receive
        external_effect -> drain_effects(Count + 1)
    after 50 ->
        Count
    end.
