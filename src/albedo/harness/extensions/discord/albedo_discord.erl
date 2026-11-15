-module(albedo_discord).
-export([open_port/1, command/2, close_port/1]).

%% The port primitives under port.gleam's reader. Gleam has no binding for
%% opening, writing to, or closing a port, and an extension may not bind OTP
%% modules directly. The reader's loop, framing, and request ids are Gleam.

-define(MAX_LINE, 65536).

%% Opens the Python bot helper under priv/python as a port the caller owns,
%% with `Env` added to the daemon's trusted environment.
open_port(Env) ->
    case paths() of
        {ok, Python, Script} ->
            Executable = albedo_process_name:python(Python, "discord"),
            try
                {ok,
                    erlang:open_port(
                        {spawn_executable, binary_to_list(Executable)},
                        [
                            binary,
                            exit_status,
                            use_stdio,
                            hide,
                            {line, ?MAX_LINE},
                            {args, ["-u", Script]},
                            {cd, filename:dirname(Script)},
                            {env,
                                'albedo@harness@trust':environment() ++
                                    [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Env]}
                        ]
                    )}
            catch
                _:Reason ->
                    {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

paths() ->
    case {os:find_executable("python3"), albedo_priv:dir()} of
        {false, _} ->
            {error, <<"python3 not found on PATH">>};
        {_, {error, _}} ->
            {error, <<"albedo priv directory not found">>};
        {Python, Priv} ->
            {ok, Python, filename:absname(filename:join([Priv, "python", "albedo_discord.py"]))}
    end.

%% A port that has already closed raises; that is an error, not a crash.
command(Port, Data) ->
    try port_command(Port, Data) of
        _ -> {ok, nil}
    catch
        _:_ -> {error, nil}
    end.

close_port(Port) ->
    _ =
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
    nil.
