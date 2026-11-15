%% The port half of albedo/daemon/changes: one command whose exit status,
%% timeout and stdout cap the caller tells apart. This stays Erlang because
%% Gleam has no port library. daemon/changes runs the commands side by side,
%% splits patches and reads untracked files.
-module(albedo_changes).

-export([run/5]).

%% The gleam Ran: {ran, Status, Stdout, Truncated} once the program exited
%% before the deadline, stdout kept up to Cap bytes; else missing or late.
%% Stderr is dropped: a missing upstream candidate fails on every poll, and
%% the daemon log is no place for that.
run(Program, Args, Cwd, TimeoutMs, Cap) ->
    case {os:find_executable(unicode:characters_to_list(Program)), os:find_executable("sh")} of
        {false, _} ->
            {error, missing};
        {_, false} ->
            {error, missing};
        {Exe, Sh} ->
            Quiet = [
                <<"-c">>,
                <<"exec \"$0\" \"$@\" 2>/dev/null">>,
                unicode:characters_to_binary(Exe)
                | Args
            ],
            try
                open_port(
                    {spawn_executable, Sh},
                    [
                        {args, Quiet},
                        {cd, Cwd},
                        exit_status,
                        binary,
                        hide,
                        {env, albedo_usage_core:command_env()}
                    ]
                )
            of
                Port ->
                    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
                    drain(Port, [], 0, Cap, Deadline)
            catch
                error:_ -> {error, missing}
            end
    end.

drain(Port, Acc, Size, Cap, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when Size >= Cap ->
            drain(Port, Acc, Size + byte_size(Data), Cap, Deadline);
        {Port, {data, Data}} ->
            drain(Port, [Data | Acc], Size + byte_size(Data), Cap, Deadline);
        {Port, {exit_status, Status}} ->
            Bytes = iolist_to_binary(lists:reverse(Acc)),
            Kept = binary:part(Bytes, 0, min(Cap, byte_size(Bytes))),
            {ok, {ran, Status, Kept, Size > Cap}}
    after Remaining ->
        albedo_usage_core:kill(Port),
        {error, late}
    end.
