%% The claimed PID runs the job itself. A separate monitor only retires the
%% claim, so killing the returned PID cannot leave an unlinked job behind.
-module(albedo_sdk_once).
-export([start/3]).
-define(TABLE, albedo_sdk_once).

start(Namespace, Key, Job) ->
    Claim = {Namespace, Key},
    Caller = self(),
    Go = make_ref(),
    {Worker, Monitor} = spawn_monitor(fun() -> worker(Claim, Caller, Go, Job) end),
    case claim(Claim, Worker) of
        true ->
            spawn(fun() -> retire(Claim, Worker) end),
            Worker ! Go,
            receive
                {Go, started} ->
                    demonitor(Monitor, [flush]),
                    {ok, Worker};
                {'DOWN', Monitor, process, Worker, _} ->
                    {error, nil}
            end;
        false ->
            exit(Worker, kill),
            receive
                {'DOWN', Monitor, process, Worker, _} -> ok
            end,
            {error, nil}
    end.

claim(Claim, Worker) ->
    case albedo_registry:claim(?TABLE, Claim, Worker) of
        true ->
            true;
        false ->
            case albedo_registry:lookup(?TABLE, Claim) of
                {ok, Previous} ->
                    case is_process_alive(Previous) of
                        true ->
                            false;
                        false ->
                            albedo_registry:release(?TABLE, Claim, Previous),
                            claim(Claim, Worker)
                    end;
                undefined ->
                    claim(Claim, Worker)
            end
    end.

worker(_Claim, Caller, Go, Job) ->
    CallerMonitor = monitor(process, Caller),
    receive
        Go ->
            case is_process_alive(Caller) of
                true ->
                    demonitor(CallerMonitor, [flush]),
                    Caller ! {Go, started},
                    Job();
                false ->
                    ok
            end;
        {'DOWN', CallerMonitor, process, Caller, _} ->
            ok
    end.

retire(Claim, Worker) ->
    Monitor = monitor(process, Worker),
    receive
        {'DOWN', Monitor, process, Worker, _} -> ok
    end,
    albedo_registry:release(?TABLE, Claim, Worker).
