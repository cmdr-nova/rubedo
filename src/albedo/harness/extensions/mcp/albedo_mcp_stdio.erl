-module(albedo_mcp_stdio).
%% The port a stdio MCP server runs behind, owned by the client process that
%% opens it: newline-delimited frames in, lines out. This stays Erlang because
%% opening, writing to, and closing a port raise on failure and gleam_erlang
%% has no port binding. servers.gleam owns the executable, environment, and
%% launcher lookups.

-export([open/3, send/2, close/1, classify/2]).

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
