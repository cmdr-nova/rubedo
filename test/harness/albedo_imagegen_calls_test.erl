%% Admission-owner and caller failure cannot be injected through the public
%% model API without adding test-only daemon endpoints. These native lifecycle
%% tests use process monitors and acknowledged work barriers, never live HTTP,
%% credentials, generation, or sleeps. Keep this generator ordered: the private
%% admission owner is shared by every case in this VM.
-module(albedo_imagegen_calls_test).
-include_lib("eunit/include/eunit.hrl").

lifecycle_test_() ->
    {inorder, [
        {"gate death stops accepted work and replies normally", fun() ->
            isolated(fun gate_death/0)
        end},
        {"caller death stops accepted work", fun() -> isolated(fun caller_death/0) end},
        {"coordinator death still stops accepted work", fun() ->
            isolated(fun coordinator_death/0)
        end},
        {"parked coordinator dies with its gate", fun() -> isolated(fun parked_gate_death/0) end},
        {"ordinary completion preserves its result", fun() -> isolated(fun completion/0) end},
        {"admission refuses missing duplicate and cancelled calls", fun() ->
            isolated(fun admission/0)
        end},
        {"session cap releases cancelled slots", fun() -> isolated(fun session_cap/0) end},
        {"queued run cancellation retains capacity until termination", fun() ->
            isolated(fun queued_cancel/0)
        end},
        {"call ids reject terminal newlines", fun valid_ids/0}
    ]}.

isolated(Run) ->
    put(image_test_pids, []),
    try
        Run()
    after
        [stop(Pid) || Pid <- get(image_test_pids)],
        erase(image_test_pids)
    end.

track(Pid) ->
    put(image_test_pids, [Pid | get(image_test_pids)]),
    Pid.

gate() ->
    track(global:whereis_name({albedo_imagegen_calls, admission})).

start() ->
    Session = session(),
    Id = <<"active">>,
    ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, Id)),
    Gate = gate(),
    Test = self(),
    Tag = make_ref(),
    {Caller, CallerMonitor} = spawn_monitor(fun() ->
        Reply = albedo_imagegen_calls:with_call(Session, Id, fun() ->
            Test ! {Tag, started, self()},
            receive
                finish -> {ok, completed}
            end
        end),
        Test ! {Tag, reply, Reply}
    end),
    track(Caller),
    Worker =
        receive
            {Tag, started, Pid} -> track(Pid)
        after 2000 -> error(work_did_not_start)
        end,
    {links, Links} = process_info(Worker, links),
    [Coordinator] = [Pid || Pid <- Links, is_pid(Pid)],
    track(Coordinator),
    {Gate, Coordinator, Caller, CallerMonitor, Worker, Tag}.

gate_death() ->
    {Gate, _Coordinator, Caller, CallerMonitor, Worker, Tag} = start(),
    WorkerMonitor = monitor(process, Worker),
    stop(Gate),
    down(Worker, WorkerMonitor),
    ?assertMatch({error, _}, reply(Tag)),
    normal_down(Caller, CallerMonitor).

caller_death() ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, _Tag} = start(),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    exit(Caller, kill),
    down(Caller, CallerMonitor),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor).

coordinator_death() ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(),
    WorkerMonitor = monitor(process, Worker),
    stop(Coordinator),
    down(Worker, WorkerMonitor),
    ?assertMatch({error, _}, reply(Tag)),
    normal_down(Caller, CallerMonitor).

parked_gate_death() ->
    ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(session(), <<"parked">>)),
    Gate = gate(),
    {monitors, Monitors} = process_info(Gate, monitors),
    [Coordinator] = [Pid || {process, Pid} <- Monitors, is_pid(Pid)],
    track(Coordinator),
    CoordinatorMonitor = monitor(process, Coordinator),
    stop(Gate),
    down(Coordinator, CoordinatorMonitor).

completion() ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    Worker ! finish,
    ?assertEqual({ok, completed}, reply(Tag)),
    normal_down(Caller, CallerMonitor),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor).

admission() ->
    Session = session(),
    Id = <<"admission">>,
    MustNotRun = fun() -> {ok, unadmitted_work_ran} end,
    ?assertMatch({error, _}, albedo_imagegen_calls:with_call(Session, Id, MustNotRun)),
    gate(),
    ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, Id)),
    ?assertMatch({error, _}, albedo_imagegen_calls:begin_call(Session, Id)),
    ?assertEqual(nil, albedo_imagegen_calls:cancel(Session, Id)),
    ?assertEqual(nil, albedo_imagegen_calls:cancel(Session, Id)),
    ?assertMatch({error, _}, albedo_imagegen_calls:with_call(Session, Id, MustNotRun)).

session_cap() ->
    Session = session(),
    Ids = [integer_to_binary(N) || N <- lists:seq(1, 8)],
    [?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, Id)) || Id <- Ids],
    gate(),
    try
        ?assertMatch({error, _}, albedo_imagegen_calls:begin_call(Session, <<"ninth">>)),
        albedo_imagegen_calls:cancel(Session, hd(Ids)),
        ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, <<"ninth">>))
    after
        [albedo_imagegen_calls:cancel(Session, Id) || Id <- [<<"ninth">> | Ids]]
    end.

queued_cancel() ->
    Session = session(),
    Id = <<"queued">>,
    ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, Id)),
    Gate = gate(),
    {monitors, Monitors} = process_info(Gate, monitors),
    [Coordinator] = [Pid || {process, Pid} <- Monitors, is_pid(Pid)],
    track(Coordinator),
    true = erlang:suspend_process(Coordinator),
    Test = self(),
    Tag = make_ref(),
    try
        %% Queue run first, while preventing the coordinator from consuming it.
        Coordinator !
            {run, self(), make_ref(), fun() ->
                Test ! {Tag, worker, self()},
                receive
                    finish -> {ok, completed}
                end
            end},
        Canceller = track(
            spawn(fun() ->
                receive
                    go -> ok
                end,
                Result = albedo_imagegen_calls:cancel(Session, Id),
                Test ! {Tag, cancelled, Result}
            end)
        ),
        erlang:trace(Canceller, true, ['receive']),
        Canceller ! go,
        receive
            {trace, Canceller, 'receive', {_, {stopping, Coordinator}}} -> ok
        after 2000 -> error(cancel_did_not_wait_for_coordinator)
        end,
        erlang:trace(Canceller, false, ['receive']),
        %% Cancellation has reached the gate, but cleanup cannot yet finish.
        ?assert(is_process_alive(Canceller)),
        [
            ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, integer_to_binary(N)))
         || N <- lists:seq(1, 7)
        ],
        ?assertMatch({error, _}, albedo_imagegen_calls:begin_call(Session, <<"overflow">>)),
        true = erlang:resume_process(Coordinator),
        receive
            {Tag, cancelled, nil} -> ok
        after 2000 -> error(cancel_did_not_finish)
        end,
        ?assertNot(is_process_alive(Coordinator)),
        receive
            {Tag, worker, Worker} -> ?assertNot(is_process_alive(Worker))
        after 0 -> ok
        end,
        ?assertEqual({ok, nil}, albedo_imagegen_calls:begin_call(Session, <<"replacement">>))
    after
        try
            erlang:resume_process(Coordinator)
        catch
            error:badarg -> ok
        end
    end.

valid_ids() ->
    [
        ?assertNot(albedo_imagegen_calls:valid_id(Id))
     || Id <-
            [<<>>, <<"abc\n">>, <<"abc\r\n">>, <<"a b">>, binary:copy(<<"a">>, 129)]
    ],
    ?assert(albedo_imagegen_calls:valid_id(<<"aZ09_-">>)),
    ?assert(albedo_imagegen_calls:valid_id(binary:copy(<<"a">>, 128))).

session() -> integer_to_binary(erlang:unique_integer([positive, monotonic])).

reply(Tag) ->
    receive
        {Tag, reply, Reply} -> Reply
    after 2000 -> error(outer_call_did_not_reply)
    end.

normal_down(Pid, Monitor) ->
    receive
        {'DOWN', Monitor, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error({caller_did_not_end, Pid})
    end.

down(Pid, Monitor) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 2000 -> error({process_survived, Pid})
    end.

stop(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    down(Pid, Monitor).
