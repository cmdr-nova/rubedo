%% Faults operate on renamed copies, never the running application's modules.
-module(albedo_extension_worker_test_support).
-export([failed_preparations/0, gated_spawn/1, timeout/2, send_ready/2, ready_subject/0, remember_monitor/1]).

failed_preparations() ->
    Helper = 'albedo@harness@extension@worker',
    Copy = albedo_worker_fault_copy,
    load_copy(Helper, Copy, helper),
    try
        lists:foreach(fun({Module, Function, Name}) ->
            load_copy(Module, Name, caller),
            try
                lists:foreach(fun(Mode) -> attempt(Name, Function, Mode) end,
                              [before_ready, ready_in_flight])
            after unload(Name) end
        end, [
            {'albedo@harness@extensions@warm@extension', prepare,
             albedo_warm_fault_copy},
            {'albedo@harness@extensions@persistent_agent@extension', prepare_former,
             albedo_former_fault_copy}
        ]),
        true
    after unload(Copy) end.

attempt(Module, Function, Mode) ->
    Controller = self(),
    {Caller, CallerMonitor} = spawn_monitor(fun() ->
        put(worker_fault_controller, Controller),
        put(worker_fault_mode, Mode),
        {error, _} = apply(Module, Function, [nil, <<"test">>, <<"/tmp">>]),
        %% Check only this attempt's subject and monitor identities.
        {error, nil} = 'gleam@erlang@process':'receive'(get(worker_fault_ready), 0),
        lists:foreach(fun(Ref) ->
            receive {'DOWN', Ref, process, _, _} -> error(stale_down)
            after 0 -> ok end
        end, get(worker_fault_monitors)),
        Controller ! {finished, self()}
    end),
    Worker = receive {worker, Caller, Pid} -> Pid
             after 1000 -> error(worker_not_spawned) end,
    Monitor = monitor(process, Worker),
    try
        case Mode of
            before_ready -> ok;
            ready_in_flight ->
                receive {ready, Worker} -> ok
                after 1000 -> error(worker_not_ready) end
        end,
        Caller ! settle,
        receive {finished, Caller} -> ok
        after 1000 -> error(startup_not_settled) end,
        false = is_process_alive(Worker),
        receive {'DOWN', Monitor, process, Worker, _} -> ok
        after 1000 -> error(worker_not_terminated) end,
        receive {'DOWN', CallerMonitor, process, Caller, normal} -> ok
        after 1000 -> error(caller_failed) end
    after
        kill_wait(Worker), kill_wait(Caller),
        demonitor(Monitor, [flush]), demonitor(CallerMonitor, [flush])
    end.

ready_subject() ->
    Subject = 'gleam@erlang@process':new_subject(),
    put(worker_fault_ready, Subject),
    Subject.

remember_monitor(Pid) ->
    Ref = 'gleam@erlang@process':monitor(Pid),
    Previous = case get(worker_fault_monitors) of undefined -> []; X -> X end,
    put(worker_fault_monitors, [Ref | Previous]),
    Ref.

gated_spawn(Body) ->
    Controller = get(worker_fault_controller),
    Mode = get(worker_fault_mode),
    Caller = self(),
    Pid = proc_lib:spawn(fun() ->
        put(worker_fault_controller, Controller),
        case Mode of
            before_ready -> receive release -> Body() end;
            ready_in_flight -> Body()
        end
    end),
    Controller ! {worker, Caller, Pid},
    Pid.

timeout(_Selector, _Deadline) ->
    receive settle -> {error, nil} end.

send_ready(Subject, Inbox) ->
    'gleam@erlang@process':send(Subject, Inbox),
    get(worker_fault_controller) ! {ready, self()},
    nil.

load_copy(Module, Name, Kind) ->
    Beam = code:which(Module),
    Path = filename:join([filename:dirname(filename:dirname(Beam)),
                          "_gleam_artefacts", atom_to_list(Module) ++ ".abstr"]),
    {ok, Binary} = file:read_file(Path),
    Forms = patch(binary_to_term(Binary), Module, Name, Kind),
    {ok, Name, Code} = compile:forms(Forms, [binary, export_all, nowarn_export_all]),
    {module, Name} = code:load_binary(Name, "worker-fault-test", Code).

patch({attribute, Line, module, Module}, Module, Name, _) ->
    {attribute, Line, module, Name};
patch({call, L, {remote, R, {atom, A, 'gleam@erlang@process'},
                          {atom, B, new_subject}}, []}, _, _, helper) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, ready_subject}}, []};
patch({call, L, {remote, R, {atom, A, 'gleam@erlang@process'},
                          {atom, B, monitor}}, Args}, Module, Name, helper) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, remember_monitor}},
     patch(Args, Module, Name, helper)};
patch({call, L, {remote, R, {atom, A, proc_lib}, {atom, B, spawn}}, Args},
      Module, Name, helper) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gated_spawn}},
     patch(Args, Module, Name, helper)};
patch({call, L, {remote, R, {atom, A, gleam_erlang_ffi},
                          {atom, B, select}}, [_, _] = Args}, Module, Name, helper) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, timeout}},
     patch(Args, Module, Name, helper)};
patch({call, L, {remote, R, {atom, A, 'gleam@erlang@process'},
                          {atom, B, send}}, Args}, Module, Name, caller) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, send_ready}},
     patch(Args, Module, Name, caller)};
patch('albedo@harness@extension@worker', _, _, caller) -> albedo_worker_fault_copy;
patch(Module, Module, Name, _) -> Name;
patch(Tuple, Module, Name, Kind) when is_tuple(Tuple) ->
    list_to_tuple([patch(X, Module, Name, Kind) || X <- tuple_to_list(Tuple)]);
patch(List, Module, Name, Kind) when is_list(List) ->
    [patch(X, Module, Name, Kind) || X <- List];
patch(Value, _, _, _) -> Value.

kill_wait(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Monitor, process, Pid, _} -> ok end.

unload(Module) -> code:purge(Module), code:delete(Module).
