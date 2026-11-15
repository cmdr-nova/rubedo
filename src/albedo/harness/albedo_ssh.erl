%% The port half of albedo/harness/ssh. Gleam has no port binding, so this
%% stays Erlang: one run of priv/python/albedo_ssh.py, and one remote command
%% over ssh with its input on stdin. ssh.gleam owns the probe cache, the
%% waiting callers, and what every answer means.
-module(albedo_ssh).
-export([exec/5, helper/3]).

%% One remote command over ssh (Argv ends with the target), Input written to
%% its stdin: its stdout once it exits 0 within TimeoutMs, else why not.
exec(Argv, Command, AuthSock, Input, TimeoutMs) ->
    [Ssh | Options] = Argv,
    Env =
        case AuthSock of
            {some, Sock} ->
                [
                    {"SSH_AUTH_SOCK", binary_to_list(Sock)}
                    | 'albedo@harness@kernel@environment':clean()
                ];
            none ->
                'albedo@harness@kernel@environment':clean()
        end,
    case os:find_executable(binary_to_list(Ssh)) of
        false ->
            {error, <<"ssh not found on PATH">>};
        Exe ->
            try
                open_port(
                    {spawn_executable, Exe},
                    [
                        binary,
                        exit_status,
                        use_stdio,
                        hide,
                        {args, [binary_to_list(A) || A <- Options ++ [Command]]},
                        {env, Env}
                    ]
                )
            of
                Port ->
                    _ =
                        try
                            port_command(Port, Input)
                        catch
                            _:_ -> ok
                        end,
                    collect(Port, [], erlang:monotonic_time(millisecond) + TimeoutMs, none, <<>>)
            catch
                _:Reason -> {error, text(io_lib:format("~p", [Reason]))}
            end
    end.

%% One run of albedo_ssh.py with Args: its stdout, or why there is none.
%% Given {some, OnLine}, each line goes to it as soon as it is complete.
helper(Args, Wait, OnLine) ->
    case 'albedo@harness@kernel@python_tree':local_paths() of
        {ok, {Python, Kernel}} ->
            Helper = filename:join(filename:dirname(Kernel), <<"albedo_ssh.py">>),
            Executable = albedo_process_name:python(Python, "ssh"),
            try
                open_port(
                    {spawn_executable, binary_to_list(Executable)},
                    [
                        binary,
                        exit_status,
                        use_stdio,
                        hide,
                        {args, ["-u", binary_to_list(Helper) | [binary_to_list(A) || A <- Args]]},
                        {env, 'albedo@harness@kernel@environment':clean()}
                    ]
                )
            of
                Port ->
                    Lines =
                        case OnLine of
                            {some, Fun} -> Fun;
                            none -> none
                        end,
                    collect(Port, [], erlang:monotonic_time(millisecond) + Wait, Lines, <<>>)
            catch
                _:Reason -> {error, text(io_lib:format("~p", [Reason]))}
            end;
        {error, {unavailable, Why}} ->
            {error, text(Why)}
    end.

%% Without OnLine nothing is split, so a large one-line answer (a gather)
%% is never copied again per chunk.
collect(Port, Acc, Deadline, OnLine, Partial) ->
    receive
        {Port, {data, Data}} when OnLine =:= none ->
            collect(Port, [Data | Acc], Deadline, none, Partial);
        {Port, {data, Data}} ->
            [Rest | Lines] = lists:reverse(
                binary:split(<<Partial/binary, Data/binary>>, <<"\n">>, [global])
            ),
            lists:foreach(OnLine, lists:reverse(Lines)),
            collect(Port, [Data | Acc], Deadline, OnLine, Rest);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Status}} ->
            {error, text(io_lib:format("albedo_ssh.py exited ~p", [Status]))}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        _ =
            try
                port_close(Port)
            catch
                _:_ -> ok
            end,
        {error, <<"albedo_ssh.py timed out">>}
    end.

text(Chars) -> unicode:characters_to_binary(Chars).
