%% Trace the maintenance sweep while it is blocked on a held session owner.
-module(albedo_maintenance_probe).
-export([maintenance_json/1]).

%% Hold a real owner across several timer ticks, then let the sweep encounter
%% its death. Calls are traced at the worker boundary, without reading registry
%% state or assuming where its maintenance field is stored.
maintenance_json(Id) ->
    {some, Session} = 'albedo@session':live(Id),
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Session),
    Module = 'albedo@lifecycle@maintenance',
    {module, Module} = code:ensure_loaded(Module),
    %% The registry admits one maintenance worker at a time, so the probe
    %% observes the run slot empty before it suspends anything: a worker
    %% already inside run would hold the admission slot across the suspend,
    %% its call untraced, and the entry window would see no run at all.
    %% Tracing goes on first, so every run call is traced from the wait on.
    erlang:trace_pattern({Module, run, 1}, true, [local]),
    erlang:trace(all, true, [call, {tracer, self()}]),
    try
        await_run_slot(Module, erlang:monotonic_time(millisecond) + 15000),
        erlang:suspend_process(Owner),
        First =
            receive
                {trace, Pid, call, {Module, run, [_]}} -> Pid
            after 3000 -> error(maintenance_not_started)
            end,
        Deadline = erlang:monotonic_time(millisecond) + 2000,
        {Workers, Admitted} = maintenance_calls(Module, Deadline, [First], 1),
        %% The worker still running is the one blocked on the held owner.
        Blocked =
            case [W || W <- Workers, is_process_alive(W)] of
                [] -> error(no_worker_blocked_on_the_owner);
                Live -> [{monitor(process, W), W} || W <- Live]
            end,
        exit(Owner, kill),
        lists:foreach(
            fun({Monitor, Worker}) ->
                receive
                    {'DOWN', Monitor, process, Worker, normal} -> ok;
                    {'DOWN', Monitor, process, Worker, Reason} -> error({sweep_failed, Reason})
                after 7000 -> error(maintenance_still_blocked)
                end
            end,
            Blocked
        ),
        json:encode(#{admitted => Admitted, outcome => <<"completed">>})
    after
        erlang:trace(all, false, [call]),
        erlang:trace_pattern({Module, run, 1}, false, [local]),
        try
            erlang:resume_process(Owner)
        catch
            _:_ -> ok
        end
    end.

%% Admitted is the most workers inside run/1 at once. A worker whose call
%% reached the owner just before the suspend finishes, and the next sweep
%% starts another one: two workers in the window, but one at a time.
maintenance_calls(Module, Deadline, Workers, Admitted) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {trace, Pid, call, {Module, run, [_]}} ->
            Running = 1 + length([W || W <- Workers, is_process_alive(W)]),
            maintenance_calls(Module, Deadline, [Pid | Workers], max(Admitted, Running))
    after Remaining -> {Workers, Admitted}
    end.

%% No process is inside maintenance:run/1 when the probe suspends the owner.
%% Calls traced while waiting belong to workers that finished before the
%% suspend and are drained uncounted: the admission window starts at the
%% suspend. A call that slips past the last drain may still reach the owner
%% before the suspend and finish; maintenance_calls/4 counts overlap, not calls.
await_run_slot(Module, Deadline) ->
    drain_run_calls(Module),
    case run_slot_busy(Module) of
        false ->
            ok;
        true ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    error(maintenance_worker_stuck);
                false ->
                    receive
                    after 50 -> ok
                    end,
                    await_run_slot(Module, Deadline)
            end
    end.

drain_run_calls(Module) ->
    receive
        {trace, _, call, {Module, run, [_]}} -> drain_run_calls(Module)
    after 0 -> ok
    end.

run_slot_busy(Module) ->
    lists:any(fun(Pid) -> in_run(Pid, Module) end, erlang:processes()).

in_run(Pid, Module) ->
    case process_info(Pid, current_stacktrace) of
        {current_stacktrace, Frames} ->
            lists:any(
                fun({M, F, A, _}) -> {M, F, A} =:= {Module, run, 1} end,
                Frames
            );
        undefined ->
            false
    end.
