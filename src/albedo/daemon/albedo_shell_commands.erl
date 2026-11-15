%% The shell helper's port: its lifetime, its framed output and the owner's
%% stop. This stays Erlang because Gleam has no port library and the loop
%% receives the port's and the owner monitor's raw messages. Capture files,
%% UTF-8 ranges and domain state live in daemon/shell_commands and
%% daemon/shell_capture.
-module(albedo_shell_commands).
-export([start/4, stop/1]).

start(Cwd, Command, Receive, Failed) ->
    Owner = self(),
    spawn(fun() ->
        process_flag(trap_exit, true),
        Monitor = erlang:monitor(process, Owner),
        try
            {ok, {Python, Kernel}} = 'albedo@harness@kernel@python_tree':local_paths(),
            Script = filename:join(filename:dirname(Kernel), <<"albedo_user_shell.py">>),
            Port = open_port(
                {spawn_executable, binary_to_list(Python)},
                [
                    binary,
                    {packet, 4},
                    use_stdio,
                    exit_status,
                    hide,
                    {args, ["-u", binary_to_list(Script)]},
                    {env, 'albedo@harness@kernel@environment':clean()}
                ]
            ),
            port_command(Port, json:encode(#{cwd => Cwd, command => Command})),
            try
                loop(Port, Monitor, Receive, Failed, false)
            after
                close_port(Port)
            end
        catch
            Class:Reason ->
                Failed(
                    unicode:characters_to_binary(
                        io_lib:format("shell helper ~p: ~p", [Class, Reason])
                    )
                )
        end
    end).

stop(Pid) ->
    Pid ! stop,
    nil.

loop(Port, Monitor, Receive, Failed, Ended) ->
    receive
        {Port, {data, Data}} ->
            %% One bounded frame is outstanding. Acknowledging only after its
            %% storage callback applies backpressure all the way to the child.
            Outcome =
                try
                    Receive(Data)
                catch
                    Class:Error ->
                        {error,
                            unicode:characters_to_binary(
                                io_lib:format("shell capture ~p: ~p", [Class, Error])
                            )}
                end,
            case Outcome of
                {ok, nil} ->
                    IsEnd =
                        case json:decode(Data) of
                            #{<<"type">> := <<"ended">>} -> true;
                            _ -> Ended
                        end,
                    port_command(Port, <<"ack">>),
                    loop(Port, Monitor, Receive, Failed, IsEnd);
                {error, Reason} ->
                    %% Preserve the worker handle until group cleanup finishes.
                    %% Do not persist more frames after any capture failure.
                    port_command(Port, <<"stop">>),
                    port_command(Port, <<"ack">>),
                    drain(Port, Monitor, Failed, Reason)
            end;
        stop ->
            port_command(Port, <<"stop">>),
            loop(Port, Monitor, Receive, Failed, Ended);
        {'DOWN', Monitor, process, _, _} ->
            %% Closing stdin makes the helper terminate its owned group. It is
            %% intentionally not killed: its checked TERM/KILL ladder must finish.
            close_port(Port),
            Failed(<<"session owner stopped">>);
        {Port, {exit_status, Code}} ->
            case Ended of
                true -> ok;
                false -> Failed(<<"shell helper exited: ", (integer_to_binary(Code))/binary>>)
            end;
        {'EXIT', Port, Reason} ->
            case Ended of
                true ->
                    ok;
                false ->
                    Failed(
                        unicode:characters_to_binary(
                            io_lib:format("shell helper port: ~p", [Reason])
                        )
                    )
            end
    end.

close_port(Port) ->
    try
        port_close(Port)
    catch
        error:badarg -> ok
    end.

%% A failed capture still owns the child. Drain/ACK without retaining output
%% until its supervisor exits after the checked process-group termination.
drain(Port, Monitor, Failed, Reason) ->
    receive
        {Port, {data, _}} ->
            port_command(Port, <<"ack">>),
            drain(Port, Monitor, Failed, Reason);
        {Port, {exit_status, _}} ->
            Failed(Reason);
        {'EXIT', Port, _} ->
            Failed(Reason);
        {'DOWN', Monitor, process, _, _} ->
            close_port(Port),
            Failed(<<"session owner stopped">>);
        stop ->
            port_command(Port, <<"stop">>),
            drain(Port, Monitor, Failed, Reason)
    end.
