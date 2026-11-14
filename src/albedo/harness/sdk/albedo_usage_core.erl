%% Port I/O for albedo/harness/sdk/usage_feed and sdk/subprocess, which own
%% executable lookup, the environment allowlist, timeouts, output caps, and
%% every message. This stays Erlang because a port's messages need a
%% selective receive on that port, which a Gleam selector cannot do without
%% taking the caller's other messages, and the timeout cleanup kills the child
%% through its OS pid. Nothing the envelope or a response carries is ever
%% logged: both can hold credentials.
-module(albedo_usage_core).

-export([run/6, command_env/0, kill/1]).

%% Runs Executable with Args and the port environment Env, writes Stdin
%% (none or {some, Data}) without a newline, and reads stdout until the
%% child exits: {exited, Status, Output}, or timed_out after TimeoutMs, when
%% the child is killed. Cap (none or {some, Bytes}) bounds the kept stdout;
%% the rest is read and discarded. Stderr is not collected.
run(Executable, Args, Stdin, Env, TimeoutMs, Cap) ->
    Port = open_port(
        {spawn_executable, Executable},
        [{args, Args}, exit_status, binary, hide, {env, Env}]
    ),
    case Stdin of
        {some, Data} -> Port ! {self(), {command, Data}};
        none -> ok
    end,
    Limit =
        case Cap of
            {some, Bytes} -> Bytes;
            none -> infinity
        end,
    drain(Port, [], 0, Limit, erlang:monotonic_time(millisecond) + TimeoutMs).

%% The command allowlist as a port environment, for core Erlang callers.
%% sdk/subprocess owns the list.
command_env() -> 'albedo@harness@sdk@subprocess':command_environment().

%% A receive's `after` is an idle timeout: a child that trickles a byte now
%% and then never trips it. The deadline is computed once and counts down
%% across every chunk.
drain(Port, Acc, Size, Limit, Deadline) ->
    receive
        {Port, {data, Data}} ->
            {Kept, Size2} = cap(Size, Limit, Data),
            Next =
                case Kept of
                    <<>> -> Acc;
                    _ -> [Kept | Acc]
                end,
            drain(Port, Next, Size2, Limit, Deadline);
        {Port, {exit_status, Status}} ->
            close_port(Port),
            {exited, Status, iolist_to_binary(lists:reverse(Acc))}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        kill(Port),
        timed_out
    end.

cap(Size, infinity, Data) ->
    {Data, Size + byte_size(Data)};
cap(Size, Limit, _Data) when Size >= Limit ->
    {<<>>, Size};
cap(Size, Limit, Data) ->
    Room = Limit - Size,
    case byte_size(Data) =< Room of
        true -> {Data, Size + byte_size(Data)};
        false -> {binary:part(Data, 0, Room), Limit}
    end.

%% port_close closes the pipes; a child blocked on the network would keep
%% running. The child is ours, so the timeout path takes its pid and sends
%% KILL. A pid that already exited and was reaped makes kill itself fail,
%% which is the outcome we wanted anyway.
kill(Port) ->
    Pid =
        case erlang:port_info(Port, os_pid) of
            {os_pid, OsPid} when is_integer(OsPid) -> OsPid;
            _ -> false
        end,
    close_port(Port),
    case Pid of
        false ->
            ok;
        _ ->
            Kill =
                case os:find_executable("kill") of
                    false ->
                        erlang:error({missing_executable, "kill executable not found in PATH"});
                    Executable ->
                        Executable
                end,
            Killer = open_port(
                {spawn_executable, Kill},
                [
                    {args, ["-KILL", integer_to_list(Pid)]},
                    exit_status,
                    binary,
                    hide
                ]
            ),
            receive
                {Killer, {exit_status, _}} -> ok
            after 1000 ->
                close_port(Killer)
            end
    end.

close_port(Port) ->
    try
        port_close(Port)
    catch
        _:_ -> true
    end.
