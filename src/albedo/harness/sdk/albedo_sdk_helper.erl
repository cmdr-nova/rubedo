%% The lifetime owner watches the caller before opening its port. Cancellation
%% uses the helper control stream; Python owns command creation and group cleanup.
-module(albedo_sdk_helper).
-export([run/4]).

run(Script, Label, Request, Wait) ->
    Caller = self(),
    Ref = make_ref(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        CallerMonitor = monitor(process, Caller),
        Result = run_owned(Script, Label, Request, Wait, CallerMonitor),
        Caller ! {Ref, Result}
    end),
    receive
        {Ref, Result} ->
            demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Owner, Reason} ->
            {start_failed, describe(Reason)}
    end.

run_owned(Script, Label, Request, Wait, CallerMonitor) ->
    case albedo_python:local_paths() of
        {error, Reason} ->
            {start_failed, describe(Reason)};
        {ok, {Python, Kernel}} ->
            Helper = filename:join(filename:dirname(Kernel), Script),
            Executable = albedo_process_name:python(Python, binary_to_list(Label)),
            try
                open_port({spawn_executable, binary_to_list(Executable)}, [
                    binary,
                    exit_status,
                    use_stdio,
                    hide,
                    {args, ["-u", binary_to_list(Helper)]},
                    {env, albedo_python:clean_environment()}
                ])
            of
                Port ->
                    try
                        true = port_command(Port, [Request, $\n]),
                        collect(Port, CallerMonitor, [], erlang:monotonic_time(millisecond) + Wait)
                    catch
                        _:Reason -> cancel(Port, {start_failed, describe(Reason)})
                    end
            catch
                _:Reason -> {start_failed, describe(Reason)}
            end
    end.

collect(Port, Monitor, Output, Deadline) ->
    receive
        {Port, {data, Data}} -> collect(Port, Monitor, [Output, Data], Deadline);
        {Port, {exit_status, Status}} -> {exited, Status, iolist_to_binary(Output)};
        {'DOWN', Monitor, process, _, _} -> cancel(Port, timed_out);
        {'EXIT', Port, Reason} -> {start_failed, describe(Reason)}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        cancel(Port, timed_out)
    end.

cancel(Port, Outcome) ->
    try
        port_command(Port, <<0>>)
    catch
        _:_ -> ok
    end,
    settle(Port, Outcome, erlang:monotonic_time(millisecond) + 5000).

settle(Port, Outcome, Deadline) ->
    receive
        {Port, {data, _}} -> settle(Port, Outcome, Deadline);
        {Port, {exit_status, 125}} -> {start_failed, <<"helper command cleanup failed">>};
        {Port, {exit_status, _}} -> Outcome;
        {'EXIT', Port, normal} -> settle(Port, Outcome, Deadline);
        {'EXIT', Port, Reason} -> {start_failed, describe(Reason)}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
        {start_failed, <<"helper cleanup did not acknowledge cancellation">>}
    end.

describe(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).
