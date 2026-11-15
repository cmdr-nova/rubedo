%% Exercise the real runtime while a kernel port owner cannot confirm its stop.
-module(albedo_kernel_stop_probe).
-export([run_json/5, failure_json/3, boot_fifo_json/2]).

host() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Runtime.

run_json(Id, Other, Cwd, KernelId, Action) ->
    Runtime = host(),
    Parent = self(),
    [Kernel] = [P || P <- processes(), proc_lib:get_label(P) =:= {albedo_kernel, KernelId}],
    true = erlang:suspend_process(Kernel),
    try
        spawn(fun() -> Parent ! {deleted, stop(Runtime, Id, Action)} end),
        queued(Kernel, erlang:monotonic_time(millisecond) + 5000),
        Start = erlang:monotonic_time(millisecond),
        Observed = 'albedo@harness@runtime':observe_loaded(Runtime, Other, 1000),
        ReadMs = erlang:monotonic_time(millisecond) - Start,
        spawn(fun() ->
            Parent ! {other, 'albedo@harness@runtime':open_session(Runtime, Other, Cwd)}
        end),
        OtherReady =
            receive
                {other, {ok, _}} -> true
            after 4000 -> false
            end,
        'albedo@harness@runtime':open_session_async(Runtime, Id, Cwd, fun(Value) ->
            Parent ! {replacement, Value}
        end),
        %% A later observation is a barrier: the actor has processed the open.
        _ = 'albedo@harness@runtime':observe_loaded(Runtime, Other, 1000),
        Blocked =
            receive
                {replacement, _} -> false
            after 0 -> true
            end,
        true = erlang:resume_process(Kernel),
        Deleted =
            receive
                {deleted, Result} -> Result =:= {ok, nil} orelse Result =:= nil
            after 15000 -> false
            end,
        Replaced =
            receive
                {replacement, {ok, New}} ->
                    not is_process_alive(Kernel) andalso 'albedo@harness@runtime':alive(New)
            after 15000 -> false
            end,
        json:encode(#{
            observed => element(1, Observed) =:= ok,
            read_ms => ReadMs,
            other_ready => OtherReady,
            same_session_blocked => Blocked,
            deleted => Deleted,
            replaced => Replaced
        })
    after
        try
            erlang:resume_process(Kernel)
        catch
            error:badarg -> ok
        end
    end.

%% A stop the driver has not taken yet: {albedo_kernel, driver.Stop(Reply)}.
queued(Kernel, Deadline) ->
    {messages, Messages} = process_info(Kernel, messages),
    case
        lists:any(
            fun
                ({albedo_kernel, {stop, {subject, _, _}}}) -> true;
                (_) -> false
            end,
            Messages
        )
    of
        true ->
            hd([From || {albedo_kernel, {stop, {subject, From, _}}} <- Messages]);
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(stop_not_queued);
                false -> receive
                    after 5 -> queued(Kernel, Deadline)
                    end
            end
    end.

stop(Runtime, Id, delete) -> 'albedo@harness@runtime':delete_session(Runtime, Id);
stop(Runtime, Id, reset) -> 'albedo@harness@runtime':reset_session(Runtime, Id);
stop(Runtime, Id, forget) -> 'albedo@harness@runtime':forget_session(Runtime, Id).

failure_json(Id, KernelId, Cwd) ->
    Runtime = host(),
    Parent = self(),
    [Kernel] = [P || P <- processes(), proc_lib:get_label(P) =:= {albedo_kernel, KernelId}],
    true = erlang:suspend_process(Kernel),
    try
        spawn(fun() -> Parent ! {failed, stop(Runtime, Id, delete)} end),
        Worker = queued(Kernel, erlang:monotonic_time(millisecond) + 5000),
        exit(Worker, kill),
        Failed =
            receive
                {failed, {error, Reason}} -> is_binary(Reason)
            after 5000 -> false
            end,
        Held = 'albedo@harness@runtime':held_kernels(Runtime),
        Refused =
            case 'albedo@harness@runtime':open_session(Runtime, Id, Cwd) of
                {error, _} -> true;
                _ -> false
            end,
        Monitor = monitor(process, Kernel),
        true = erlang:resume_process(Kernel),
        receive
            {'DOWN', Monitor, process, Kernel, _} -> ok
        after 10000 -> error(old_kernel_did_not_stop)
        end,
        Retry = stop(Runtime, Id, delete) =:= {ok, nil},
        json:encode(#{
            reported => Failed,
            retained => lists:keymember(Id, 1, Held),
            refused => Refused,
            retry => Retry
        })
    after
        try
            erlang:resume_process(Kernel)
        catch
            error:badarg -> ok
        end
    end.

%% A caller's expired reply budget must not cancel its accepted Reset.
boot_fifo_json(Id, Cwd) ->
    Runtime = host(),
    Parent = self(),
    Store = 'albedo@harness@runtime':ledger(Runtime),
    Writer = 'albedo@harness@sdk@store':owner(Store),
    true = erlang:suspend_process(Writer),
    try
        'albedo@harness@runtime':open_session_async(Runtime, Id, Cwd, fun(Value) ->
            Parent ! {first, Value}
        end),
        _ = 'albedo@harness@runtime':loaded_sessions(Runtime),
        spawn(fun() ->
            Expired =
                try
                    'albedo@harness@runtime':reset_session(Runtime, Id),
                    false
                catch
                    error:_ -> true
                end,
            Caller = self(),
            'albedo@harness@runtime':open_session_async(Runtime, Id, Cwd, fun(Value) ->
                Parent ! {after_reset, Value},
                Caller ! boot_finished
            end),
            Parent ! {reset_expired, Expired},
            receive
                boot_finished -> ok
            after 30000 -> error(next_boot_not_settled)
            end
        end),
        Expired =
            receive
                {reset_expired, Value} -> Value
            after 12000 -> error(reset_did_not_expire)
            end,
        _ = 'albedo@harness@runtime':loaded_sessions(Runtime),
        true = erlang:resume_process(Writer),
        First =
            receive
                {first, {ok, Value1}} -> Value1
            after 15000 -> error(first_boot_did_not_finish)
            end,
        Next =
            receive
                {after_reset, {ok, Value2}} -> Value2
            after 15000 -> error(next_boot_did_not_finish)
            end,
        json:encode(#{
            expired => Expired,
            old_stopped => not 'albedo@harness@runtime':alive(First),
            replacement_alive => 'albedo@harness@runtime':alive(Next)
        })
    after
        try
            erlang:resume_process(Writer)
        catch
            error:badarg -> ok
        end
    end.
