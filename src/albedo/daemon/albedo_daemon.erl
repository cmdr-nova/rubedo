%% The daemon's process and host helpers live in lifecycle.gleam,
%% host_memory.gleam and build_identity.gleam. This module keeps the request
%% guard, which catches an exception by class and stack, and two entry points
%% that harness modules still bind by this name.
-module(albedo_daemon).
-export([env/1, kernel_pressure/1, http_request/1]).

%% Bound by albedo_instruction_files and harness/runtime.gleam.
env(Name) -> 'albedo@daemon@lifecycle':env(Name).

%% Bound by harness/runtime/boot.gleam.
kernel_pressure(Live) -> 'albedo@daemon@host_memory':live_kernel_pressure(Live).

%% An admitted HTTP request can outlive the worker/store it was handed just
%% before shutdown. Only that call transport failure becomes an unavailable
%% response; application errors retain their original class and stacktrace.
http_request(Handle) ->
    try
        {ok, Handle()}
    catch
        error:#{
            module := <<"gleam/erlang/process">>,
            function := <<"perform_call">>,
            message := Message
        } = Reason:Stack ->
            case Message of
                <<"callee exited: ", _/binary>> ->
                    {error, unavailable(Message, Stack)};
                <<"Callee subject had no owner">> ->
                    {error, unavailable(Message, Stack)};
                <<"callee did not send reply before timeout">> ->
                    {error, unavailable(Message, Stack)};
                _ ->
                    erlang:raise(error, Reason, Stack)
            end
    end.

%% The failed call and the albedo functions on the stack that made it.
unavailable(Message, Stack) ->
    Callers = [
        io_lib:format("~s:~s", [M, F])
     || {M, F, _, _} <- Stack,
        lists:prefix("albedo@", atom_to_list(M))
    ],
    case Callers of
        [] -> Message;
        _ -> unicode:characters_to_binary([Message, " in ", lists:join(" < ", Callers)])
    end.
