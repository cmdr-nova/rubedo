%% Gates hold only renamed compiled copies at process/readiness boundaries.
-module(albedo_extension_worker_test_support).
-export([
    ownership/0,
    startup_failures/0,
    gated_spawn/1,
    ready_subject/0,
    gated_ready/2,
    startup_receive/2
]).

-define(WORKER, 'albedo@harness@extension@worker').
-define(PROCESS, 'gleam@erlang@process').
-define(EXTENSION, 'albedo@harness@extension').

ownership() ->
    lists:foreach(
        fun lifetime/1,
        [
            preparer_normal,
            preparer_killed,
            runtime_before,
            runtime_after,
            adopted,
            wrong_caller,
            ordered
        ]
    ),
    with_copy(fun() ->
        lists:foreach(fun gated_death/1, [before_ready, after_ready])
    end),
    true.

lifetime(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Preparer, PreparationMonitor} = spawn_monitor(fun() ->
        Owner = ?EXTENSION:preparation_owner(Runtime),
        {ok, Started} = ?WORKER:start(Owner, fun(Running) -> serve(Running, Controller) end, 5000),
        Controller ! {prepared, self(), Started},
        receive
            finish -> ok
        end
    end),
    Started =
        receive
            {prepared, Preparer, Value} -> Value
        after 5000 -> error(no_preparation)
        end,
    {started, Inbox, Adopt, Close} = Started,
    {ok, Worker} = ?PROCESS:subject_owner(Inbox),
    Monitor = monitor(process, Worker),
    try
        case Mode of
            preparer_normal ->
                Preparer ! finish,
                down(PreparationMonitor, Preparer),
                down_normal(Monitor, Worker);
            preparer_killed ->
                kill_wait(Preparer),
                down_normal(Monitor, Worker);
            runtime_before ->
                kill_wait(Runtime),
                down_normal(Monitor, Worker),
                {error, _} = Adopt();
            runtime_after ->
                ok = adopt(Runtime, Adopt),
                kill_wait(Runtime),
                down_normal(Monitor, Worker);
            adopted ->
                ok = adopt(Runtime, Adopt),
                Preparer ! finish,
                down(PreparationMonitor, Preparer),
                ok = adopt(Runtime, Adopt),
                ?PROCESS:send(Inbox, alive),
                receive
                    {business, Worker, alive} -> ok
                after 5000 -> error(not_alive)
                end;
            wrong_caller ->
                {error, _} = Adopt(),
                ok = adopt(Runtime, Adopt);
            ordered ->
                ?PROCESS:send(Inbox, first),
                ?PROCESS:send(Inbox, second),
                %% A refused lifecycle call proves the unadopted loop has run
                %% past the queued business messages without consuming them.
                {error, _} = Adopt(),
                receive
                    {business, Worker, _} -> error(ran_before_adoption)
                after 0 -> ok
                end,
                ok = adopt(Runtime, Adopt),
                receive
                    {business, Worker, first} -> ok
                after 5000 -> error(first_missing)
                end,
                receive
                    {business, Worker, second} -> ok
                after 5000 -> error(second_missing)
                end
        end,
        Close(),
        false = is_process_alive(Worker),
        Close(),
        {error, _} = Adopt()
    after
        kill_wait(Worker),
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(Monitor, [flush]),
        demonitor(PreparationMonitor, [flush])
    end.

runtime() ->
    receive
        {adopt, Caller, Adopt} ->
            Caller ! {adopted, self(), Adopt()},
            runtime()
    end.

adopt(Runtime, Adopt) ->
    Runtime ! {adopt, self(), Adopt},
    receive
        {adopted, Runtime, {ok, nil}} -> ok
    after 5000 -> error(adoption_failed)
    end.

serve(Running, Controller) ->
    case ?WORKER:'receive'(Running) of
        {ok, Message} ->
            Controller ! {business, self(), Message},
            serve(Running, Controller);
        {error, nil} ->
            nil
    end.

gated_death(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Preparer, PreparationMonitor} = spawn_monitor(fun() ->
        put(controller, Controller),
        put(mode, Mode),
        Owner = ?EXTENSION:preparation_owner(Runtime),
        albedo_worker_fault_copy:start(Owner, fun(_) -> error(unadopted_run) end, 5000)
    end),
    Worker =
        receive
            {worker, Preparer, Pid} -> Pid
        after 5000 -> error(no_worker)
        end,
    Monitor = monitor(process, Worker),
    try
        case Mode of
            before_ready ->
                ok;
            after_ready ->
                receive
                    {ready, Worker} -> ok
                after 5000 -> error(no_ready)
                end
        end,
        kill_wait(Preparer),
        Worker ! release,
        down_normal(Monitor, Worker)
    after
        kill_wait(Worker),
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(Monitor, [flush]),
        demonitor(PreparationMonitor, [flush])
    end.

startup_failures() ->
    with_copy(fun() ->
        lists:foreach(fun startup_failure/1, [before_ready, after_ready])
    end),
    true.

startup_failure(Mode) ->
    Controller = self(),
    Runtime = spawn(fun runtime/0),
    {Preparer, PreparationMonitor} = spawn_monitor(fun() ->
        put(controller, Controller),
        put(mode, Mode),
        put(fail_startup, true),
        Owner = ?EXTENSION:preparation_owner(Runtime),
        {error, nil} = albedo_worker_fault_copy:start(
            Owner, fun(_) -> error(unadopted_run) end, 5000
        ),
        {error, nil} = ?PROCESS:'receive'(get(ready_subject), 0),
        Controller ! {failed_cleanly, self()}
    end),
    Worker =
        receive
            {worker, Preparer, Pid} -> Pid
        after 5000 -> error(no_worker)
        end,
    Monitor = monitor(process, Worker),
    try
        case Mode of
            before_ready ->
                ok;
            after_ready ->
                receive
                    {ready, Worker} -> ok
                after 5000 -> error(no_ready)
                end
        end,
        Preparer ! fail,
        receive
            {failed_cleanly, Preparer} -> ok
        after 5000 -> error(startup_not_settled)
        end,
        false = is_process_alive(Worker),
        down(Monitor, Worker),
        down(PreparationMonitor, Preparer)
    after
        kill_wait(Worker),
        kill_wait(Preparer),
        kill_wait(Runtime),
        demonitor(Monitor, [flush]),
        demonitor(PreparationMonitor, [flush])
    end.

ready_subject() ->
    Subject = ?PROCESS:new_subject(),
    put(ready_subject, Subject),
    Subject.

gated_spawn(Body) ->
    Controller = get(controller),
    Mode = get(mode),
    Caller = self(),
    Pid = proc_lib:spawn(fun() ->
        put(controller, Controller),
        put(mode, Mode),
        Body()
    end),
    Controller ! {worker, Caller, Pid},
    Pid.

gated_ready(Subject, Message) ->
    case Message of
        {ready, _, _} ->
            case get(mode) of
                before_ready ->
                    receive
                        release -> ok
                    end;
                after_ready ->
                    ok
            end,
            ?PROCESS:send(Subject, Message),
            get(controller) ! {ready, self()},
            nil;
        _ ->
            ?PROCESS:send(Subject, Message)
    end.

startup_receive(Selector, Timeout) ->
    case get(controller) of
        undefined ->
            gleam_erlang_ffi:select(Selector, Timeout);
        _ ->
            %% Hold start after readiness and before its returned value.
            receive
                fail -> {error, nil}
            end
    end.

with_copy(Run) ->
    Module = ?WORKER,
    Name = albedo_worker_fault_copy,
    Beam = code:which(Module),
    Path = filename:join([
        filename:dirname(filename:dirname(Beam)),
        "_gleam_artefacts",
        atom_to_list(Module) ++ ".abstr"
    ]),
    {ok, Binary} = file:read_file(Path),
    Forms = patch(binary_to_term(Binary), Module, Name),
    {ok, Name, Code} = compile:forms(Forms, [binary, export_all, nowarn_export_all]),
    {module, Name} = code:load_binary(Name, "worker-fault-test", Code),
    try
        Run()
    after
        code:purge(Name),
        code:delete(Name)
    end.

patch({attribute, L, module, Module}, Module, Name) ->
    {attribute, L, module, Name};
patch({call, L, {remote, R, {atom, A, ?PROCESS}, {atom, B, new_subject}}, []}, _, _) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, ready_subject}}, []};
patch({call, L, {remote, R, {atom, A, proc_lib}, {atom, B, spawn}}, Args}, Module, Name) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gated_spawn}}, patch(Args, Module, Name)};
patch({call, L, {remote, R, {atom, A, ?PROCESS}, {atom, B, send}}, Args}, Module, Name) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, gated_ready}}, patch(Args, Module, Name)};
patch(
    {call, L, {remote, R, {atom, A, gleam_erlang_ffi}, {atom, B, select}}, [_, _] = Args},
    Module,
    Name
) ->
    {call, L, {remote, R, {atom, A, ?MODULE}, {atom, B, startup_receive}},
        patch(Args, Module, Name)};
patch(Module, Module, Name) ->
    Name;
patch(Tuple, Module, Name) when is_tuple(Tuple) ->
    list_to_tuple([patch(X, Module, Name) || X <- tuple_to_list(Tuple)]);
patch(List, Module, Name) when is_list(List) -> [patch(X, Module, Name) || X <- List];
patch(Value, _, _) ->
    Value.

down_normal(Monitor, Pid) ->
    receive
        {'DOWN', Monitor, process, Pid, normal} -> ok;
        {'DOWN', Monitor, process, Pid, Reason} -> error({worker_crashed, Reason})
    after 5000 -> error({process_survived, Pid})
    end.

down(Monitor, Pid) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 -> error({process_survived, Pid})
    end.

kill_wait(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    down(Monitor, Pid).
