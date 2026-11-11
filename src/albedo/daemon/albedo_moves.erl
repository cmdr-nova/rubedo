%% The process half of albedo/daemon/moves: the ssh port a move's driver talks
%% to the target daemon through, and the claim that keeps one driver per move.
%%
%% The port runs albedo_transfer_relay.py on the target over ssh. Every frame
%% on it is 4-byte length-prefixed ({packet, 4}): the relay's hello first, then
%% two frames per call each way (a JSON header, then the raw body).
-module(albedo_moves).
-export([open/4, call/4, close/1, claim/1]).

%% Starts the relay (Argv ends with the target) and waits for its hello.
open(Argv, Command, AuthSock, TimeoutMs) ->
    [Ssh | Options] = Argv,
    Env =
        case AuthSock of
            {some, Sock} ->
                [{"SSH_AUTH_SOCK", binary_to_list(Sock)} | albedo_python:clean_environment()];
            none ->
                albedo_python:clean_environment()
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
                        {packet, 4},
                        exit_status,
                        use_stdio,
                        hide,
                        {args, [binary_to_list(A) || A <- Options ++ [Command]]},
                        {env, Env}
                    ]
                )
            of
                Port ->
                    case frame(Port, deadline(TimeoutMs)) of
                        {ok, Hello} ->
                            {ok, {Port, Hello}};
                        {error, Why} ->
                            close(Port),
                            {error, Why}
                    end
            catch
                _:Reason -> {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
            end
    end.

%% One call: the header and body out, the answer's header and body back.
call(Port, Header, Body, TimeoutMs) ->
    try
        true = port_command(Port, Header),
        true = port_command(Port, Body),
        Deadline = deadline(TimeoutMs),
        case frame(Port, Deadline) of
            {ok, Answer} ->
                case frame(Port, Deadline) of
                    {ok, Bytes} ->
                        {ok, {Answer, Bytes}};
                    {error, Why} ->
                        close(Port),
                        {error, Why}
                end;
            {error, Why} ->
                close(Port),
                {error, Why}
        end
    catch
        error:badarg -> {error, <<"the connection to the target is closed">>}
    end.

close(Port) ->
    _ =
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
    receive
        {Port, {exit_status, _}} -> ok
    after 0 -> ok
    end,
    nil.

%% True for the first live process to claim a move; it holds it until it exits.
claim(Id) ->
    global:register_name({albedo_move, Id}, self()) =:= yes.

deadline(TimeoutMs) -> erlang:monotonic_time(millisecond) + TimeoutMs.

frame(Port, Deadline) ->
    receive
        {Port, {data, Data}} ->
            {ok, Data};
        {Port, {exit_status, Status}} ->
            {error, iolist_to_binary(io_lib:format("ssh exited with status ~p", [Status]))}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        {error, <<"the target stopped answering">>}
    end.
