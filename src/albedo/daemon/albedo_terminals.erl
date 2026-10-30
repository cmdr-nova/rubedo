%% Interactive pseudo-terminal sessions owned by the daemon.
%%
%% Each terminal runs priv/python/albedo_pty.py over a 4-byte-framed port,
%% retains a bounded tail of output bytes so a reconnecting browser tab or
%% board switch restores the screen in place, and reaps its process group on
%% explicit close, idle expiry, or daemon shutdown.
-module(albedo_terminals).
-export([attach/7, detach/2, input/2, resize/3, signal/2, close/1, stop_all/0]).

-define(SERVER, albedo_terminals_manager).
-define(MAX_TERMINALS, 32).
-define(STARTUP_TIMEOUT_MS, 10000).
-define(CALL_TIMEOUT_MS, 15000).
-define(HISTORY_LIMIT, 262144).
-define(RUNNING_IDLE_MS, 1800000).
-define(EXITED_IDLE_MS, 300000).

-define(FRAME_READY, 0).
-define(FRAME_DATA, 1).
-define(FRAME_RESIZE, 2).
-define(FRAME_EXIT, 2).
-define(FRAME_STOP, 3).
-define(FRAME_SIGNAL, 4).

attach(Id, Cwd, Shell, Cols, Rows, Restart, Notify) ->
    Caller = self(),
    case ensure_manager() of
        {ok, Manager} ->
            Ref = erlang:monitor(process, Manager),
            Manager ! {ensure, Id, Cwd, Shell, Cols, Rows, Restart, Caller, Ref},
            receive
                {Ref, {ok, Worker}} ->
                    erlang:demonitor(Ref, [flush]),
                    attach_worker(Worker, Cols, Rows, Caller, Notify);
                {Ref, {error, Reason}} ->
                    erlang:demonitor(Ref, [flush]),
                    {error, Reason};
                {'DOWN', Ref, process, Manager, _} ->
                    {error, <<"terminal manager unavailable">>}
            after ?CALL_TIMEOUT_MS ->
                erlang:demonitor(Ref, [flush]),
                {error, <<"terminal startup timed out">>}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

attach_worker(Worker, Cols, Rows, Caller, Notify) ->
    Ref = erlang:monitor(process, Worker),
    Worker ! {attach, Caller, Notify, Cols, Rows, Ref},
    receive
        {Ref, {ok, Ready}} ->
            erlang:demonitor(Ref, [flush]),
            {ok, Ready};
        {Ref, {error, Reason}} ->
            erlang:demonitor(Ref, [flush]),
            {error, Reason};
        {'DOWN', Ref, process, Worker, _} ->
            {error, <<"terminal closed">>}
    after ?CALL_TIMEOUT_MS ->
        erlang:demonitor(Ref, [flush]),
        {error, <<"terminal attach timed out">>}
    end.

detach(Id, Caller) ->
    case lookup_worker(Id) of
        {ok, Worker} -> Worker ! {detach, Caller}, ok;
        error -> ok
    end.

input(Id, Bytes) when is_binary(Bytes), byte_size(Bytes) > 0 ->
    case lookup_worker(Id) of
        {ok, Worker} -> Worker ! {input, Bytes}, ok;
        error -> ok
    end;
input(_, _) ->
    ok.

resize(Id, Cols, Rows) ->
    case lookup_worker(Id) of
        {ok, Worker} -> Worker ! {resize, clamp_cols(Cols), clamp_rows(Rows)}, ok;
        error -> ok
    end.

signal(Id, Sig) when is_integer(Sig), Sig > 0, Sig < 64 ->
    case lookup_worker(Id) of
        {ok, Worker} -> Worker ! {signal, Sig}, ok;
        error -> ok
    end;
signal(_, _) ->
    ok.

close(Id) ->
    case whereis(?SERVER) of
        undefined -> ok;
        Manager ->
            Ref = erlang:monitor(process, Manager),
            Manager ! {close, Id, self(), Ref},
            receive
                {Ref, ok} -> erlang:demonitor(Ref, [flush]), ok;
                {'DOWN', Ref, process, Manager, _} -> ok
            after 5000 ->
                erlang:demonitor(Ref, [flush]),
                ok
            end
    end.

stop_all() ->
    case whereis(?SERVER) of
        undefined -> ok;
        Manager ->
            Ref = erlang:monitor(process, Manager),
            Manager ! {stop_all, self(), Ref},
            receive
                {Ref, ok} -> erlang:demonitor(Ref, [flush]), ok;
                {'DOWN', Ref, process, Manager, _} -> ok
            after 5000 ->
                erlang:demonitor(Ref, [flush]),
                ok
            end
    end.

lookup_worker(Id) ->
    case whereis(?SERVER) of
        undefined -> error;
        Manager ->
            Ref = erlang:monitor(process, Manager),
            Manager ! {lookup, Id, self(), Ref},
            receive
                {Ref, Result} -> erlang:demonitor(Ref, [flush]), Result;
                {'DOWN', Ref, process, Manager, _} -> error
            after 2000 ->
                erlang:demonitor(Ref, [flush]),
                error
            end
    end.

ensure_manager() ->
    case whereis(?SERVER) of
        Pid when is_pid(Pid) -> {ok, Pid};
        undefined ->
            Parent = self(),
            Ref = make_ref(),
            Pid = spawn(fun() ->
                try register(?SERVER, self()) of
                    true ->
                        Parent ! {Ref, {ok, self()}},
                        manager_loop(#{}, #{})
                catch
                    error:badarg ->
                        case whereis(?SERVER) of
                            Existing when is_pid(Existing) -> Parent ! {Ref, {ok, Existing}};
                            undefined -> Parent ! {Ref, {error, <<"could not start terminal manager">>}}
                        end
                end
            end),
            Mon = erlang:monitor(process, Pid),
            receive
                {Ref, Result} -> erlang:demonitor(Mon, [flush]), Result;
                {'DOWN', Mon, process, Pid, _} -> {error, <<"terminal manager exited">>}
            after 5000 ->
                erlang:demonitor(Mon, [flush]),
                {error, <<"terminal manager timed out">>}
            end
    end.

manager_loop(ById, ByPid) ->
    receive
        {lookup, Id, From, Ref} ->
            Reply = case maps:find(Id, ById) of
                {ok, {Worker, _}} -> {ok, Worker};
                error -> error
            end,
            From ! {Ref, Reply},
            manager_loop(ById, ByPid);

        {ensure, Id, Cwd, Shell, Cols, Rows, Restart, From, Ref} ->
            case maps:find(Id, ById) of
                {ok, {Worker, _Mon}} when not Restart ->
                    From ! {Ref, {ok, Worker}},
                    manager_loop(ById, ByPid);
                {ok, {OldWorker, OldMon}} ->
                    erlang:demonitor(OldMon, [flush]),
                    restart_worker_sync(OldWorker, From),
                    spawn_into_manager(Id, Cwd, Shell, Cols, Rows, From, Ref, maps:remove(Id, ById), maps:remove(OldWorker, ByPid));
                error ->
                    case maps:size(ById) >= ?MAX_TERMINALS of
                        true ->
                            From ! {Ref, {error, <<"terminal limit reached (at most 32 open terminals)">>}},
                            manager_loop(ById, ByPid);
                        false ->
                            spawn_into_manager(Id, Cwd, Shell, Cols, Rows, From, Ref, ById, ByPid)
                    end
            end;

        {close, Id, From, Ref} ->
            {ById1, ByPid1} = case maps:take(Id, ById) of
                {{Worker, Mon}, RestById} ->
                    erlang:demonitor(Mon, [flush]),
                    stop_worker_sync(Worker),
                    {RestById, maps:remove(Worker, ByPid)};
                error ->
                    {ById, ByPid}
            end,
            From ! {Ref, ok},
            manager_loop(ById1, ByPid1);

        {stop_all, From, Ref} ->
            maps:foreach(fun(_Id, {Worker, Mon}) ->
                erlang:demonitor(Mon, [flush]),
                stop_worker_sync(Worker)
            end, ById),
            From ! {Ref, ok},
            manager_loop(#{}, #{});

        {'DOWN', _Mon, process, Worker, _Reason} ->
            case maps:take(Worker, ByPid) of
                {Id, RestByPid} -> manager_loop(maps:remove(Id, ById), RestByPid);
                error -> manager_loop(ById, ByPid)
            end;

        _ ->
            manager_loop(ById, ByPid)
    end.

spawn_into_manager(Id, Cwd, Shell, Cols, Rows, From, Ref, ById, ByPid) ->
    case start_worker(Id, Cwd, Shell, clamp_cols(Cols), clamp_rows(Rows)) of
        {ok, Worker} ->
            Mon = erlang:monitor(process, Worker),
            From ! {Ref, {ok, Worker}},
            manager_loop(ById#{Id => {Worker, Mon}}, ByPid#{Worker => Id});
        {error, Reason} ->
            From ! {Ref, {error, Reason}},
            manager_loop(ById, ByPid)
    end.

stop_worker_sync(Worker) ->
    stop_worker_sync(Worker, stop).

restart_worker_sync(Worker, Caller) ->
    stop_worker_sync(Worker, {restart, Caller}).

stop_worker_sync(Worker, Message) ->
    Mon = erlang:monitor(process, Worker),
    Worker ! Message,
    receive
        {'DOWN', Mon, process, Worker, _} -> ok
    after 2000 ->
        exit(Worker, kill),
        erlang:demonitor(Mon, [flush]),
        ok
    end.

start_worker(Id, Cwd, Shell, Cols, Rows) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        case open_pty_port(Cwd, Shell, Cols, Rows) of
            {ok, Port, ActualCwd, ActualShell} ->
                Parent ! {Ref, {ok, self()}},
                Timer = schedule_idle(running),
                worker_loop(#{
                    id => Id,
                    port => Port,
                    cwd => ActualCwd,
                    shell => ActualShell,
                    cols => Cols,
                    rows => Rows,
                    status => running,
                    history => <<>>,
                    watchers => #{},
                    idle_timer => Timer
                });
            {error, Reason} ->
                logger:error("open_pty_port failed: ~p", [Reason]),
                Parent ! {Ref, {error, Reason}}
        end
    end),
    receive
        {Ref, Result} ->
            erlang:demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, _} ->
            {error, <<"terminal process failed to start">>}
    after ?STARTUP_TIMEOUT_MS ->
        erlang:demonitor(Mon, [flush]),
        exit(Pid, kill),
        {error, <<"terminal startup timed out">>}
    end.

open_pty_port(Cwd, Shell, Cols, Rows) ->
    case albedo_python:local_paths() of
        {ok, {Python, KernelScript}} ->
            PtyScript = filename:join(filename:dirname(KernelScript), <<"albedo_pty.py">>),
            Env = albedo_python:clean_environment(),
            Executable = albedo_process_name:python(Python, "pty"),
            try open_port({spawn_executable, binary_to_list(Executable)}, [
                binary,
                {packet, 4},
                use_stdio,
                exit_status,
                hide,
                {args, ["-u", binary_to_list(PtyScript)]},
                {env, Env}
            ]) of
                Port ->
                    BaseMap = #{cwd => Cwd, cols => Cols, rows => Rows},
                    Map = case Shell of
                        <<>> -> BaseMap;
                        _ -> BaseMap#{shell => Shell}
                    end,
                    Spec = iolist_to_binary(json:encode(Map)),
                    port_command(Port, Spec),
                    await_ready(Port, Cwd)
            catch
                _:Reason ->
                    {error, unicode:characters_to_binary(io_lib:format("could not spawn terminal: ~p", [Reason]))}
            end;
        {error, {_, Detail}} ->
            {error, Detail};
        {error, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

await_ready(Port, FallbackCwd) ->
    receive
        {Port, {data, <<?FRAME_READY:8, Json/binary>>}} ->
            case try json:decode(Json) catch _:_ -> #{} end of
                Map when is_map(Map) ->
                    ActualCwd = maps:get(<<"cwd">>, Map, FallbackCwd),
                    Shell = maps:get(<<"shell">>, Map, <<"sh">>),
                    {ok, Port, ActualCwd, Shell};
                _ ->
                    {ok, Port, FallbackCwd, <<"sh">>}
            end;
        {Port, {exit_status, _}} ->
            {error, <<"shell exited during startup">>}
    after ?STARTUP_TIMEOUT_MS ->
        _ = try port_close(Port) catch _:_ -> ok end,
        {error, <<"timed out waiting for pty">>}
    end.

worker_loop(S) ->
    try do_worker_loop(S) catch C:R:St -> logger:error("worker_loop crash: ~p:~p~n~p", [C, R, St]), exit(R) end.

do_worker_loop(S = #{port := Port, watchers := Watchers, history := History}) ->
    receive
        {attach, Caller, Notify, Cols, Rows, Ref} ->
            S1 = cancel_idle(S),
            Watchers1 = case maps:find(Caller, Watchers) of
                {ok, {OldMon, _}} ->
                    erlang:demonitor(OldMon, [flush]),
                    Watchers#{Caller => {erlang:monitor(process, Caller), Notify}};
                error ->
                    Watchers#{Caller => {erlang:monitor(process, Caller), Notify}}
            end,
            S2 = maybe_resize(S1#{watchers => Watchers1}, clamp_cols(Cols), clamp_rows(Rows)),
            Ready = build_ready(S2),
            Caller ! {Ref, {ok, Ready}},
            worker_loop(S2);

        {detach, Caller} ->
            S1 = remove_watcher(Caller, S),
            worker_loop(S1);

        {'DOWN', _Mon, process, Caller, _Reason} ->
            S1 = remove_watcher(Caller, S),
            worker_loop(S1);

        {input, Bytes} ->
            case maps:get(status, S) of
                running when Port =/= none ->
                    send_port(Port, <<?FRAME_DATA:8, Bytes/binary>>);
                _ ->
                    ok
            end,
            worker_loop(S);

        {resize, Cols, Rows} ->
            worker_loop(maybe_resize(S, Cols, Rows));

        {signal, Sig} ->
            case maps:get(status, S) of
                running when Port =/= none ->
                    send_port(Port, <<?FRAME_SIGNAL:8, Sig:8>>);
                _ ->
                    ok
            end,
            worker_loop(S);

        {Port, {data, <<?FRAME_DATA:8, Chunk/binary>>}} ->
            History1 = append_history(History, Chunk),
            broadcast(Watchers, {terminal_output, Chunk}),
            worker_loop(S#{history => History1});

        {Port, {data, <<?FRAME_EXIT:8, Code:32/big-signed-integer>>}} ->
            close_port(Port),
            broadcast(Watchers, {terminal_exited, Code}),
            S1 = S#{port => none, status => {exited, Code}},
            S2 = case maps:size(Watchers) of
                0 -> reset_idle(S1);
                _ -> S1
            end,
            worker_loop(S2);

        {Port, {exit_status, Status}} ->
            case maps:get(status, S) of
                running ->
                    broadcast(Watchers, {terminal_exited, Status}),
                    S1 = S#{port => none, status => {exited, Status}},
                    S2 = case maps:size(Watchers) of
                        0 -> reset_idle(S1);
                        _ -> S1
                    end,
                    worker_loop(S2);
                _ ->
                    worker_loop(S#{port => none})
            end;

        idle_timeout ->
            case maps:size(Watchers) of
                0 ->
                    shutdown_port(Port),
                    ok;
                _ ->
                    worker_loop(S#{idle_timer => none})
            end;

        {restart, Caller} ->
            _ = cancel_idle(S),
            shutdown_port(Port),
            broadcast_without(Watchers, Caller, terminal_closed),
            ok;

        stop ->
            _ = cancel_idle(S),
            shutdown_port(Port),
            broadcast(Watchers, terminal_closed),
            ok;

        _ ->
            worker_loop(S)
    end.

maybe_resize(S = #{port := Port, cols := OldCols, rows := OldRows, status := Status}, Cols, Rows) ->
    case Cols =:= OldCols andalso Rows =:= OldRows of
        true ->
            S;
        false ->
            case Status =:= running andalso Port =/= none of
                true -> send_port(Port, <<?FRAME_RESIZE:8, Cols:16/big-unsigned-integer, Rows:16/big-unsigned-integer>>);
                false -> ok
            end,
            S#{cols => Cols, rows => Rows}
    end.

build_ready(#{id := Id, cwd := Cwd, shell := Shell, cols := Cols, rows := Rows, status := Status, history := History}) ->
    {Running, ExitCode} = case Status of
        running -> {true, none};
        {exited, Code} -> {false, {some, Code}}
    end,
    {terminal_ready, Id, Cwd, Shell, Cols, Rows, Running, ExitCode, History}.

remove_watcher(Caller, S = #{watchers := Watchers}) ->
    case maps:take(Caller, Watchers) of
        {{Mon, _}, Rest} ->
            erlang:demonitor(Mon, [flush]),
            S1 = S#{watchers => Rest},
            case maps:size(Rest) of
                0 -> reset_idle(S1);
                _ -> S1
            end;
        error ->
            S
    end.

cancel_idle(S = #{idle_timer := none}) ->
    S;
cancel_idle(S = #{idle_timer := Timer}) ->
    _ = erlang:cancel_timer(Timer),
    receive idle_timeout -> ok after 0 -> ok end,
    S#{idle_timer => none}.

reset_idle(S = #{status := Status}) ->
    S1 = cancel_idle(S),
    S1#{idle_timer => schedule_idle(Status)}.

schedule_idle(running) ->
    albedo_clock:send_after(?RUNNING_IDLE_MS, self(), idle_timeout);
schedule_idle(_) ->
    albedo_clock:send_after(?EXITED_IDLE_MS, self(), idle_timeout).

append_history(History, Chunk) ->
    Combined = <<History/binary, Chunk/binary>>,
    Size = byte_size(Combined),
    case Size > ?HISTORY_LIMIT of
        true -> binary:part(Combined, Size - ?HISTORY_LIMIT, ?HISTORY_LIMIT);
        false -> Combined
    end.

broadcast(Watchers, Event) ->
    maps:foreach(fun(_Pid, {_Mon, Notify}) ->
        try Notify(Event) catch _:_ -> ok end
    end, Watchers).

broadcast_without(Watchers, Except, Event) ->
    maps:foreach(fun(Pid, {_Mon, Notify}) ->
        case Pid =:= Except of
            true -> ok;
            false -> try Notify(Event) catch _:_ -> ok end
        end
    end, Watchers).

shutdown_port(none) ->
    ok;
shutdown_port(Port) ->
    send_port(Port, <<?FRAME_STOP:8>>),
    receive
        {Port, {exit_status, _}} -> ok
    after 300 ->
        close_port(Port)
    end.

send_port(Port, Data) ->
    _ = try port_command(Port, Data) catch _:_ -> ok end,
    ok.

close_port(none) ->
    ok;
close_port(Port) ->
    _ = try port_close(Port) catch _:_ -> ok end,
    ok.

clamp_cols(Cols) when is_integer(Cols) -> max(2, min(500, Cols));
clamp_cols(_) -> 80.

clamp_rows(Rows) when is_integer(Rows) -> max(1, min(200, Rows));
clamp_rows(_) -> 24.
