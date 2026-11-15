%% Port primitives for albedo/harness/sdk/helper.gleam, which owns the lifetime
%% owner, caller monitoring, deadlines, output collection, and cancellation.
%% This stays Erlang because opening, writing to, and closing a port raise on
%% failure and gleam_erlang has no port binding. Python owns command creation
%% and group cleanup.
-module(albedo_sdk_helper).
-export([open/2, command/2, close/1]).

%% Opens priv/python/Script under the daemon's interpreter, named
%% albedo-Label, with the cleaned environment. The caller owns the port.
open(Script, Label) ->
    case 'albedo@harness@kernel@python_tree':local_paths() of
        {error, Reason} ->
            {error, describe(Reason)};
        {ok, {Python, Kernel}} ->
            Helper = filename:join(filename:dirname(Kernel), Script),
            Executable = albedo_process_name:python(Python, binary_to_list(Label)),
            try
                {ok,
                    open_port({spawn_executable, binary_to_list(Executable)}, [
                        binary,
                        exit_status,
                        use_stdio,
                        hide,
                        {args, ["-u", binary_to_list(Helper)]},
                        {env, 'albedo@harness@kernel@environment':clean()}
                    ])}
            catch
                _:Failure -> {error, describe(Failure)}
            end
    end.

%% Writes Data to the port. A closed port is an error naming why.
command(Port, Data) ->
    try port_command(Port, Data) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, describe(Reason)}
    end.

close(Port) ->
    try
        port_close(Port)
    catch
        _:_ -> ok
    end,
    nil.

describe(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).
