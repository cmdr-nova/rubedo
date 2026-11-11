-module(albedo_store_test_support).
-export([trace_sends/1, await_sends/3, checkpoint_pid/1, with_store_cleanup/3]).

%% Trace sends from Pid to the calling test process so a test can wait until
%% messages are queued behind a suspended store writer.
trace_sends(Pid) ->
    _ = erlang:trace(Pid, true, [send, {tracer, self()}]),
    nil.

await_sends(Pid, _To, 0) ->
    _ = erlang:trace(Pid, false, [send]),
    nil;
await_sends(Pid, To, Count) ->
    receive
        {trace, Pid, send, _Message, To} ->
            await_sends(Pid, To, Count - 1);
        {trace, Pid, send, _Message, _Other} ->
            await_sends(Pid, To, Count)
    after 30000 ->
        _ = erlang:trace(Pid, false, [send]),
        error({store_test_send_not_seen, Pid, To, Count})
    end.

%% The checkpoint is the store writer's only monitored process that monitors
%% nothing but the writer. Reader pools also monitor their readers.
checkpoint_pid(Writer) ->
    {monitors, Monitors} = process_info(Writer, monitors),
    Candidates = [Pid || {process, Pid} <- Monitors, monitor_count(Pid) =:= 1],
    case Candidates of
        [Pid] -> Pid;
        _ -> error({store_test_checkpoint_not_found, Candidates})
    end.

monitor_count(Pid) ->
    case process_info(Pid, monitors) of
        {monitors, Monitors} -> length(Monitors);
        undefined -> -1
    end.

%% This test unlinks the writer to observe its failure. Teardown must also
%% stop it when the assertion that it died is the assertion that fails.
with_store_cleanup(Writer, Path, Run) ->
    try
        Run()
    after
        Monitor = monitor(process, Writer),
        exit(Writer, kill),
        receive
            {'DOWN', Monitor, process, Writer, _} -> ok
        end,
        albedo_runtime_test_support:cleanup(Path)
    end.
