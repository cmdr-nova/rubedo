%% The port half of albedo/harness/local_command. Gleam has no port binding,
%% so this stays Erlang: it opens the port with the usage feed's environment
%% allowlist, keeps stdout up to a cap, and kills the command at its deadline.
%% The Gleam module finds the program and decides what each outcome means.
-module(albedo_local_command).

-export([run/6]).

%% {exited, Status, Output} once the command exits within TimeoutMs,
%% timed_out when it does not, or {failed, Reason} when the port cannot open.
%% Output past Cap bytes is discarded; the chunk that crosses it is kept.
run(Executable, Args, Cwd, TimeoutMs, MergeStderr, Cap) ->
    Merge = [stderr_to_stdout || MergeStderr],
    try
        open_port(
            {spawn_executable, Executable},
            [
                {args, Args},
                {cd, Cwd},
                exit_status,
                binary,
                hide,
                {env, albedo_usage_core:command_env()}
                | Merge
            ]
        )
    of
        Port ->
            Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
            drain(Port, [], 0, Cap, Deadline)
    catch
        error:Reason -> {failed, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

drain(Port, Acc, Size, Cap, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _}} when Size >= Cap ->
            drain(Port, Acc, Size, Cap, Deadline);
        {Port, {data, Data}} ->
            drain(Port, [Data | Acc], Size + byte_size(Data), Cap, Deadline);
        {Port, {exit_status, Status}} ->
            {exited, Status, iolist_to_binary(lists:reverse(Acc))}
    after Remaining ->
        albedo_usage_core:kill(Port),
        timed_out
    end.
