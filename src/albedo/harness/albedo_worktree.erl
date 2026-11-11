-module(albedo_worktree).

-export([exec/4, is_dir/1, is_file/1, read_file/1, ensure_dir/1, delete_tree/1, sha256_hex/1]).

-define(OUTPUT_CAP, 1048576).

exec(Program, Args, Cwd, TimeoutMs) ->
    case os:find_executable(unicode:characters_to_list(Program)) of
        false ->
            {error, iolist_to_binary([Program, <<" is not installed or not on PATH">>])};
        Exe ->
            try
                open_port(
                    {spawn_executable, Exe},
                    [
                        {args, [unicode:characters_to_binary(A) || A <- Args]},
                        {cd, unicode:characters_to_list(Cwd)},
                        exit_status,
                        binary,
                        hide,
                        stderr_to_stdout,
                        {env, albedo_usage_core:command_env()}
                    ]
                )
            of
                Port ->
                    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
                    drain(Port, [], 0, Deadline)
            catch
                error:Reason ->
                    {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
            end
    end.

drain(Port, Acc, Size, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _}} when Size >= ?OUTPUT_CAP ->
            drain(Port, Acc, Size, Deadline);
        {Port, {data, Data}} ->
            drain(Port, [Data | Acc], Size + byte_size(Data), Deadline);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Code}} ->
            Out = string:trim(iolist_to_binary(lists:reverse(Acc))),
            case Out of
                <<>> -> {error, iolist_to_binary(io_lib:format("exited with status ~B", [Code]))};
                _ -> {error, unicode:characters_to_binary(Out)}
            end
    after Remaining ->
        albedo_usage_core:kill(Port),
        {error, <<"command timed out">>}
    end.

is_dir(Path) ->
    filelib:is_dir(unicode:characters_to_list(Path)).

is_file(Path) ->
    filelib:is_regular(unicode:characters_to_list(Path)).

read_file(Path) ->
    case file:read_file(unicode:characters_to_list(Path)) of
        {ok, Bin} ->
            case unicode:characters_to_binary(Bin) of
                Text when is_binary(Text) -> {ok, Text};
                _ -> {error, nil}
            end;
        {error, _} ->
            {error, nil}
    end.

ensure_dir(Dir) ->
    Target = filename:join(unicode:characters_to_list(Dir), "x"),
    case filelib:ensure_dir(Target) of
        ok -> {ok, nil};
        {error, Reason} -> {error, unicode:characters_to_binary(file:format_error(Reason))}
    end.

delete_tree(Dir) ->
    Path = unicode:characters_to_list(Dir),
    case filelib:is_file(Path) of
        false ->
            {ok, nil};
        true ->
            case file:del_dir_r(Path) of
                ok -> {ok, nil};
                {error, enoent} -> {ok, nil};
                {error, Reason} -> {error, unicode:characters_to_binary(file:format_error(Reason))}
            end
    end.

sha256_hex(Text) ->
    Digest = crypto:hash(sha256, unicode:characters_to_binary(Text)),
    iolist_to_binary([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Digest]).
