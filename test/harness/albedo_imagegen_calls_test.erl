%% Admission-owner and caller failure cannot be injected through the public
%% model API without adding test-only daemon endpoints. These native lifecycle
%% tests use process monitors and acknowledged work barriers, never live HTTP,
%% credentials, generation, or sleeps. Each case starts its own admission,
%% owned by the test process, and leases one session with the test process as
%% both preparer and runtime.
-module(albedo_imagegen_calls_test).
-include_lib("eunit/include/eunit.hrl").

-define(CALLS, 'albedo@harness@extensions@imagegen@calls').
-define(EXTENSION, 'albedo@harness@sdk@extension').
-define(PROCESS, 'gleam@erlang@process').

lifecycle_test_() ->
    [
        {"gate death stops accepted work and replies normally", fun() ->
            isolated(fun gate_death/1)
        end},
        {"caller death stops accepted work", fun() -> isolated(fun caller_death/1) end},
        {"coordinator death still stops accepted work", fun() ->
            isolated(fun coordinator_death/1)
        end},
        {"parked coordinator dies with its gate", fun() -> isolated(fun parked_gate_death/1) end},
        {"stopping the admission stops parked work", fun() -> isolated(fun stop_admission/1) end},
        {"a replacement lease keeps accepted work running", fun() ->
            isolated(fun replaced_lease/1)
        end},
        {"cancellation reaches work its released lease admitted", fun() ->
            isolated(fun replaced_lease_cancel/1)
        end},
        {"closing the last lease stops work before returning", fun() ->
            isolated(fun last_lease/1)
        end},
        {"a lease that dies stops its session's work", fun() -> isolated(fun lease_death/1) end},
        {"ordinary completion preserves its result", fun() -> isolated(fun completion/1) end},
        {"admission refuses missing duplicate and cancelled calls", fun() ->
            isolated(fun admission/1)
        end},
        {"admission refuses a session no lease holds", fun() -> isolated(fun unleased/1) end},
        {"admissions do not share calls", fun() -> isolated(fun separate/1) end},
        {"session cap releases cancelled slots", fun() -> isolated(fun session_cap/1) end},
        {"queued run cancellation retains capacity until termination", fun() ->
            isolated(fun queued_cancel/1)
        end},
        {"call ids reject terminal newlines", fun valid_ids/0}
    ].

isolated(Run) ->
    put(image_test_pids, []),
    try
        Run(open())
    after
        [stop(Pid) || Pid <- get(image_test_pids)],
        erase(image_test_pids)
    end.

track(Pid) ->
    put(image_test_pids, [Pid | get(image_test_pids)]),
    Pid.

%% A started admission with one leased session.
open() ->
    {ok, {started, Admission, Stop}} = ?CALLS:start(self()),
    track(gate(Admission)),
    Open = #{admission => Admission, stop => Stop},
    {Session, Lease} = held(Open),
    Open#{session => Session, lease => Lease}.

%% A fresh session leased by this process as preparer and runtime. Answers the
%% lease's close and its process.
held(Open) ->
    Session = session(),
    {Session, lease(Open, Session)}.

lease(#{admission := Admission}, Session) ->
    Before = monitored(Admission),
    Owner = ?EXTENSION:preparation_owner(self()),
    {ok, {lease, Adopt, Close}} = ?CALLS:lease(Admission, Owner, Session),
    ?assertEqual({ok, nil}, Adopt()),
    [Pid] = monitored(Admission) -- Before,
    {Close, track(Pid)}.

gate({admission, Gate}) ->
    {ok, Pid} = ?PROCESS:subject_owner(Gate),
    Pid.

monitored(Admission) ->
    {monitors, Monitors} = process_info(gate(Admission), monitors),
    Self = self(),
    [Pid || {process, Pid} <- Monitors, is_pid(Pid), Pid =/= Self].

begin_call(#{admission := Admission}, Session, Id) -> ?CALLS:'begin'(Admission, Session, Id).

cancel(#{admission := Admission}, Session, Id) -> ?CALLS:cancel(Admission, Session, Id).

with_call(#{admission := Admission}, Session, Id, Run) ->
    case ?CALLS:claim(Admission, Session, Id) of
        {ok, Call} -> ?CALLS:run(Call, Run);
        Refused -> Refused
    end.

%% The admission's parked or active coordinators: every process it monitors
%% except its owner and leases.
coordinators(#{admission := Admission, lease := {_, Lease}}) ->
    [track(Pid) || Pid <- monitored(Admission) -- [Lease]].

start(Open = #{session := Session}) ->
    Id = <<"active">>,
    ?assertEqual({ok, nil}, begin_call(Open, Session, Id)),
    Test = self(),
    Tag = make_ref(),
    {Caller, CallerMonitor} = spawn_monitor(fun() ->
        Reply = with_call(Open, Session, Id, fun() ->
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
    {gate(maps:get(admission, Open)), Coordinator, Caller, CallerMonitor, Worker, Tag}.

gate_death(Open) ->
    {Gate, _Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    WorkerMonitor = monitor(process, Worker),
    stop(Gate),
    down(Worker, WorkerMonitor),
    ?assertEqual(uncertain(<<"admission owner ended">>), reply(Tag)),
    normal_down(Caller, CallerMonitor).

caller_death(Open) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, _Tag} = start(Open),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    exit(Caller, kill),
    down(Caller, CallerMonitor),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor).

coordinator_death(Open) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    WorkerMonitor = monitor(process, Worker),
    stop(Coordinator),
    down(Worker, WorkerMonitor),
    ?assertEqual(uncertain(<<"cancelled or expired">>), reply(Tag)),
    normal_down(Caller, CallerMonitor).

parked_gate_death(Open = #{session := Session}) ->
    ?assertEqual({ok, nil}, begin_call(Open, Session, <<"parked">>)),
    [Coordinator] = coordinators(Open),
    CoordinatorMonitor = monitor(process, Coordinator),
    stop(gate(maps:get(admission, Open))),
    down(Coordinator, CoordinatorMonitor).

stop_admission(Open = #{admission := Admission, stop := Stop, session := Session}) ->
    ?assertEqual({ok, nil}, begin_call(Open, Session, <<"parked">>)),
    [Coordinator] = coordinators(Open),
    CoordinatorMonitor = monitor(process, Coordinator),
    Gate = gate(Admission),
    ?assertEqual(nil, Stop()),
    ?assertNot(is_process_alive(Gate)),
    down(Coordinator, CoordinatorMonitor),
    ?assertEqual(
        {error, <<"image generation admission unavailable or full">>},
        begin_call(Open, Session, <<"after">>)
    ),
    %% Closing a lease after the admission ended still returns.
    {Close, _} = maps:get(lease, Open),
    ?assertEqual(nil, Close()).

%% A reload prepares the replacement composition, leasing the session again,
%% before it closes the composition that admitted the call.
replace(Open = #{session := Session, lease := {Close, Lease}}) ->
    lease(Open, Session),
    ?assertEqual(nil, Close()),
    ?assertNot(is_process_alive(Lease)),
    ?assertEqual(nil, Close()),
    Open.

replaced_lease(Open) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    replace(Open),
    ?assert(is_process_alive(Coordinator)),
    ?assert(is_process_alive(Worker)),
    Worker ! finish,
    ?assertEqual({ok, completed}, reply(Tag)),
    normal_down(Caller, CallerMonitor).

replaced_lease_cancel(Open = #{session := Session}) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    replace(Open),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    ?assertEqual(nil, cancel(Open, Session, <<"active">>)),
    ?assertNot(is_process_alive(Coordinator)),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor),
    ?assertEqual(uncertain(<<"cancelled; upstream may have completed">>), reply(Tag)),
    normal_down(Caller, CallerMonitor).

last_lease(Open = #{session := Session, lease := {Close, _}}) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    {Other, _} = held(Open),
    ?assertEqual({ok, nil}, begin_call(Open, Other, <<"other">>)),
    WorkerMonitor = monitor(process, Worker),
    ?assertEqual(nil, Close()),
    %% Close confirms the coordinator ended, and with it the worker.
    ?assertNot(is_process_alive(Coordinator)),
    down(Worker, WorkerMonitor),
    ?assertEqual(uncertain(<<"admission owner ended">>), reply(Tag)),
    normal_down(Caller, CallerMonitor),
    ?assertEqual(
        {error, <<"image generation admission unavailable or full">>},
        begin_call(Open, Session, <<"after">>)
    ),
    %% Another session's lease still holds its call.
    ?assertEqual(
        {ok, completed}, with_call(Open, Other, <<"other">>, fun() -> {ok, completed} end)
    ).

lease_death(Open = #{lease := {_, Lease}}) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    stop(Lease),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor),
    ?assertEqual(uncertain(<<"admission owner ended">>), reply(Tag)),
    normal_down(Caller, CallerMonitor).

completion(Open) ->
    {_Gate, Coordinator, Caller, CallerMonitor, Worker, Tag} = start(Open),
    WorkerMonitor = monitor(process, Worker),
    CoordinatorMonitor = monitor(process, Coordinator),
    Worker ! finish,
    ?assertEqual({ok, completed}, reply(Tag)),
    normal_down(Caller, CallerMonitor),
    down(Worker, WorkerMonitor),
    down(Coordinator, CoordinatorMonitor).

admission(Open = #{session := Session}) ->
    Id = <<"admission">>,
    MustNotRun = fun() -> {ok, unadmitted_work_ran} end,
    Missing = {error, <<"image generation begin missing, cancelled, or expired; do not replay">>},
    ?assertEqual(Missing, with_call(Open, Session, Id, MustNotRun)),
    ?assertEqual(
        {error, <<"invalid image generation call_id">>},
        begin_call(Open, Session, <<"a b">>)
    ),
    ?assertEqual({ok, nil}, begin_call(Open, Session, Id)),
    ?assertEqual(
        {error, <<"image generation admission unavailable or full">>},
        begin_call(Open, Session, Id)
    ),
    ?assertEqual(nil, cancel(Open, Session, Id)),
    ?assertEqual(nil, cancel(Open, Session, Id)),
    ?assertEqual(Missing, with_call(Open, Session, Id, MustNotRun)).

unleased(Open) ->
    ?assertEqual(
        {error, <<"image generation admission unavailable or full">>},
        begin_call(Open, session(), <<"unleased">>)
    ).

%% Identity belongs to the admission handle, not to a process-wide owner.
separate(Open = #{session := Session}) ->
    Other = open(),
    lease(Other, Session),
    Id = <<"shared">>,
    ?assertEqual({ok, nil}, begin_call(Open, Session, Id)),
    ?assertEqual({ok, nil}, begin_call(Other, Session, Id)),
    ?assertEqual(nil, cancel(Other, Session, Id)),
    ?assertEqual({ok, completed}, with_call(Open, Session, Id, fun() -> {ok, completed} end)).

session_cap(Open = #{session := Session}) ->
    Ids = [integer_to_binary(N) || N <- lists:seq(1, 8)],
    [?assertEqual({ok, nil}, begin_call(Open, Session, Id)) || Id <- Ids],
    ?assertMatch({error, _}, begin_call(Open, Session, <<"ninth">>)),
    {Other, _} = held(Open),
    ?assertEqual({ok, nil}, begin_call(Open, Other, <<"ninth">>)),
    cancel(Open, Session, hd(Ids)),
    ?assertEqual({ok, nil}, begin_call(Open, Session, <<"ninth">>)).

queued_cancel(Open = #{admission := Admission, session := Session}) ->
    Id = <<"queued">>,
    ?assertEqual({ok, nil}, begin_call(Open, Session, Id)),
    {ok, {call, _, _, Coordinator, Runs, _}} = ?CALLS:claim(Admission, Session, Id),
    track(Coordinator),
    true = erlang:suspend_process(Coordinator),
    Test = self(),
    Tag = make_ref(),
    try
        %% Queue run first, while preventing the coordinator from consuming it.
        ?PROCESS:send(
            Runs,
            {run, self(), ?PROCESS:new_subject(), fun() ->
                Test ! {Tag, worker, self()},
                receive
                    finish -> {ok, completed}
                end
            end}
        ),
        Canceller = track(
            spawn(fun() ->
                receive
                    go -> ok
                end,
                Result = cancel(Open, Session, Id),
                Test ! {Tag, cancelled, Result}
            end)
        ),
        erlang:trace(Canceller, true, ['receive']),
        Canceller ! go,
        receive
            {trace, Canceller, 'receive', {_, {ok, {call, _, _, Coordinator, _, _}}}} -> ok
        after 2000 -> error(cancel_did_not_wait_for_coordinator)
        end,
        erlang:trace(Canceller, false, ['receive']),
        %% Cancellation has reached the gate, but cleanup cannot yet finish.
        ?assert(is_process_alive(Canceller)),
        [
            ?assertEqual({ok, nil}, begin_call(Open, Session, integer_to_binary(N)))
         || N <- lists:seq(1, 7)
        ],
        ?assertMatch({error, _}, begin_call(Open, Session, <<"overflow">>)),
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
        ?assertEqual({ok, nil}, begin_call(Open, Session, <<"replacement">>))
    after
        try
            erlang:resume_process(Coordinator)
        catch
            error:badarg -> ok
        end
    end.

valid_ids() ->
    [
        ?assertNot(?CALLS:valid_id(Id))
     || Id <-
            [
                <<>>,
                <<"abc\n">>,
                <<"abc\r\n">>,
                <<"a b">>,
                <<"é"/utf8>>,
                <<233>>,
                binary:copy(<<"a">>, 129)
            ]
    ],
    ?assert(?CALLS:valid_id(<<"aZ09_-">>)),
    ?assert(?CALLS:valid_id(binary:copy(<<"a">>, 128))).

uncertain(Why) ->
    {error, <<"image generation ", Why/binary, "; outcome unknown; do not automatically retry">>}.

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
