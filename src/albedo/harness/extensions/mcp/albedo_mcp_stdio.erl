-module(albedo_mcp_stdio).
%% The port a stdio MCP server runs behind, owned by the client process that
%% opens it: newline-delimited frames in, lines out. Also the OS lookups a
%% transport needs: daemon variables, executables, and the launcher script.

-export([open/3, send/2, close/1, classify/2]).
-export([environment/2, variable/1, executable/1, launcher/0]).

%% Lines longer than this arrive in pieces the client joins.
-define(LINE_BYTES, 1048576).

open(Executable, Arguments, Environment) ->
    try
        open_port(
            {spawn_executable, Executable},
            [
                {args, Arguments},
                {env, Environment},
                {line, ?LINE_BYTES},
                binary,
                use_stdio,
                exit_status,
                hide
            ]
        )
    of
        Port -> {ok, Port}
    catch
        error:Reason -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

send(Port, Frame) ->
    try port_command(Port, [Frame, $\n]) of
        true -> {ok, nil}
    catch
        error:_ -> {error, nil}
    end.

%% Closing the port closes the server's stdin, which ends it.
close(Port) ->
    try
        port_close(Port)
    catch
        error:_ -> ok
    end,
    nil.

classify(Port, {Port, {data, {eol, Bytes}}}) -> {line, Bytes, true};
classify(Port, {Port, {data, {noeol, Bytes}}}) -> {line, Bytes, false};
classify(Port, {Port, {exit_status, Status}}) -> {exited, Status};
classify(_, _) -> other.

%% The port's env list for a server given exactly `Given`, keeping only the
%% daemon variables in `Keep`. A port applies its env list in order, and a
%% later {Name, false} unsets a name an earlier entry set. A server given the
%% daemon's own variable name is the normal case, and that name is in the
%% removal list: removals go first, and never name a variable this server was
%% given.
environment(Given, Keep) ->
    Set = [{binary_to_list(Name), binary_to_list(Value)} || {Name, Value} <- Given],
    Names = [Name || {Name, _} <- Set] ++ [binary_to_list(Name) || Name <- Keep],
    Removed = [
        {Name, false}
     || Entry <- os:env(),
        Name <- [env_name(Entry)],
        not lists:member(Name, Names)
    ],
    Removed ++ Set.

env_name({Name, _}) when is_list(Name) -> Name;
env_name(Entry) when is_list(Entry) -> hd(string:split(Entry, "=", leading)).

%% The daemon's value of variable `Name`, when it is set.
variable(Name) ->
    case os:getenv(binary_to_list(Name)) of
        false -> {error, nil};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

%% An absolute path to a regular file as given, else the command found on PATH.
executable(Command) ->
    Value = binary_to_list(Command),
    case filename:pathtype(Value) of
        absolute ->
            case filelib:is_regular(Value) of
                true -> {ok, Command};
                false -> {error, nil}
            end;
        _ ->
            case os:find_executable(Value) of
                false -> {error, nil};
                Path -> {ok, unicode:characters_to_binary(Path)}
            end
    end.

%% The Python script a stdio server is launched through.
launcher() ->
    case albedo_priv:dir() of
        {error, _} -> {error, nil};
        Dir -> {ok, unicode:characters_to_binary(filename:join([Dir, "python", "mcp_stdio.py"]))}
    end.
