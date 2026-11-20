%% Deterministic fault placement for runtime ownership regressions. Every
%% function either holds a real process at a gate the test controls or reads
%% a fact from a live process; none of them injects runtime messages or
%% rewrites production modules.
-module(albedo_runtime_ownership_test_support).
-include_lib("albedo/include/albedo@runtime@state_State.hrl").
-include_lib("albedo/include/albedo@runtime@state_Runtime.hrl").

-export([
    cleanup_anchor_bound/0,
    teardown_during_cancel/0,
    await_cancelled/1,
    await_cleanup_credits/2,
    runtime_state/1,
    await_deferred/2,
    await_stopped/2,
    await_shutdown/1,
    new_gate/0,
    await_gate/1,
    submitted_count/1,
    admission_barrier/1,
    suspend/1,
    resume/1,
    kernel_pid/1,
    rebind_caller/1,
    release_and_await_finished/3,
    unknown_spare_budget/0,
    gate_spare/2,
    with_runtime_cleanup/3
]).

%% A suspended process keeps its mailbox, so a worker blocked on it stays
%% blocked until the test resumes it. Suspension is the gate; the test
%% releases it explicitly on every path.
suspend(Pid) ->
    true = erlang:suspend_process(Pid),
    nil.

resume(Pid) ->
    try erlang:resume_process(Pid) of
        _ -> nil
    catch
        error:badarg -> nil
    end.

%% The kernel handle inside a runtime Session is the kernel's port owner.
kernel_pid(Session) ->
    element(4, Session).

%% The apply worker is the process whose rebind call waits in the suspended
%% kernel driver's mailbox as {albedo_kernel, driver.Rebind(Reply, Host)}.
%% Nothing else sends that call, so the mailbox
%% names the worker without guessing from spawn order.
rebind_caller(Kernel) ->
    await_rebind(Kernel, erlang:monotonic_time(millisecond) + 15000).

await_rebind(Kernel, Deadline) ->
    {messages, Messages} = process_info(Kernel, messages),
    case [From || {albedo_kernel, {rebind, {subject, From, _}, _Host}} <- Messages] of
        [Caller | _] ->
            Caller;
        [] ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive
                    after 5 -> ok
                    end,
                    await_rebind(Kernel, Deadline);
                false ->
                    error(rebind_call_did_not_arrive)
            end
    end.

%% Trace identifies the exact worker's result without consuming the suspended
%% runtime's mailbox. Its presence, not worker readiness, establishes this race.
release_and_await_finished(Worker, Runtime, Release) ->
    %% Only the worker's send flag is traced: a call trace pattern is
    %% VM-wide, and a parallel copy of this test turning it off would lose
    %% this one's barrier.
    erlang:trace(Worker, true, [send, {tracer, self()}]),
    try
        Release(),
        Message =
            receive
                {trace, Worker, send, {_, {finished, _, _, _}} = Finished, Runtime} -> Finished
            after 15000 -> error(worker_result_not_sent)
            end,
        %% The trace may arrive before the message is enqueued. The runtime
        %% is suspended, so once the result is in its mailbox it stays there.
        await_queued(Runtime, Message, erlang:monotonic_time(millisecond) + 15000)
    after
        erlang:trace(Worker, false, [send])
    end.

await_queued(Runtime, Message, Deadline) ->
    {messages, Messages} = process_info(Runtime, messages),
    case lists:member(Message, Messages) of
        true ->
            nil;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive
                    after 1 -> await_queued(Runtime, Message, Deadline)
                    end;
                false ->
                    error(worker_result_send_did_not_finish)
            end
    end.

%% The real runtime admits a real monitored work item. Only interpreter
%% allocation is gated; the surrogate custodian has the existing runtime lifetime.
unknown_spare_budget() ->
    Boot = 'albedo@runtime@boot',
    Copy = albedo_spare_budget_boot,
    Beam = code:which(Boot),
    Path = filename:join([
        filename:dirname(filename:dirname(Beam)),
        "_gleam_artefacts",
        atom_to_list(Boot) ++ ".abstr"
    ]),
    {ok, Bytes} = file:read_file(Path),
    {ok, Copy, Binary} = compile:forms(
        spare_patch(binary_to_term(Bytes), Copy),
        [binary, export_all, nowarn_export_all]
    ),
    {module, Copy} = code:load_binary(Copy, "spare-budget-test", Binary),
    Runtime = albedo_spare_budget_runtime,
    RuntimeSource = 'albedo@runtime',
    RuntimeBeam = code:which(RuntimeSource),
    RuntimePath = filename:join([
        filename:dirname(filename:dirname(RuntimeBeam)),
        "_gleam_artefacts",
        atom_to_list(RuntimeSource) ++ ".abstr"
    ]),
    {ok, RuntimeBytes} = file:read_file(RuntimePath),
    RuntimeForms = runtime_spare_patch(binary_to_term(RuntimeBytes), Runtime, Copy),
    {ok, Runtime, RuntimeBinary} = compile:forms(
        RuntimeForms,
        [binary, export_all, nowarn_export_all]
    ),
    {module, Runtime} = code:load_binary(Runtime, "spare-budget-runtime-test", RuntimeBinary),
    {ok, Host} = Runtime:start_with_config(<<":memory:">>, {config, [], []}),
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Host#runtime.subject),
    unlink(Owner),
    persistent_term:put({?MODULE, spare_controller}, self()),
    erlang:trace_pattern({Copy, spare_abandoned, 2}, [{'_', [], [{return_trace}]}], [local]),
    erlang:trace_pattern({Copy, spare_ready, 3}, [{'_', [], [{return_trace}]}], [local]),
    erlang:trace(Owner, true, [call, {tracer, self()}]),
    try
        Runtime:want_spares(Host),
        {Worker, Custodian} =
            receive
                {spare_allocated, Pid, Resource} -> {Pid, Resource}
            after 5000 -> error(spare_not_allocated)
            end,
        Running = sys:get_state(Owner),
        [Ticket] = maps:keys(Running#state.warming),
        kill_process(Worker),
        State = settled_spare_state(Owner, Copy, Ticket),
        1 = State#state.unconfirmed_spares,
        0 = map_size(State#state.warming),
        true = is_process_alive(Custodian),
        'gleam@erlang@process':send(Host#runtime.subject, want_spares),
        'gleam@erlang@process':send(Host#runtime.subject, fill_spares),
        AfterRefill = sys:get_state(Owner),
        1 = AfterRefill#state.unconfirmed_spares,
        0 = map_size(AfterRefill#state.warming),
        [] = AfterRefill#state.spares,
        Runtime:stop(Host),
        await_process(Custodian),
        nil
    after
        try
            Runtime:stop(Host)
        catch
            _:_ -> ok
        end,
        kill_process(Owner),
        persistent_term:erase({?MODULE, spare_controller}),
        erlang:trace_pattern({Copy, spare_abandoned, 2}, false, [local]),
        erlang:trace_pattern({Copy, spare_ready, 3}, false, [local]),
        code:delete(Runtime),
        code:purge(Runtime),
        code:delete(Copy),
        code:purge(Copy)
    end.

gate_spare(Runtime, _Modules) ->
    Parent = self(),
    Custodian = spawn(fun() ->
        Monitor = monitor(process, Runtime),
        Parent ! {custodian_ready, self()},
        receive
            {'DOWN', Monitor, process, Runtime, _} -> ok
        end
    end),
    receive
        {custodian_ready, Custodian} -> ok
    end,
    persistent_term:get({?MODULE, spare_controller}) ! {spare_allocated, self(), Custodian},
    receive
        continue -> {ok, {spare, Custodian, atomics:new(1, []), #{}, fun(_) -> {ok, nil} end}}
    end.

settled_spare_state(Owner, Boot, Ticket) ->
    Function =
        receive
            {trace, Owner, call, {Boot, spare_abandoned, [_, Ticket]}} -> {spare_abandoned, 2};
            {trace, Owner, call, {Boot, spare_ready, [_, Ticket, _]}} -> {spare_ready, 3}
        after 5000 -> error(dead_worker_not_settled)
        end,
    {Name, Arity} = Function,
    receive
        {trace, Owner, return_from, {Boot, Name, Arity}, State} -> State
    after 5000 -> error(spare_settlement_did_not_return)
    end.

kill_process(Pid) ->
    exit(Pid, kill),
    await_process(Pid).
await_process(Pid) ->
    Monitor = monitor(process, Pid),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 -> error({process_survived, Pid})
    end.

spare_patch({attribute, L, module, _}, Copy) ->
    {attribute, L, module, Copy};
spare_patch({remote, L, {atom, A, 'albedo@kernel'}, {atom, B, start_spare}}, _) ->
    {remote, L, {atom, A, ?MODULE}, {atom, B, gate_spare}};
spare_patch(Tuple, Copy) when is_tuple(Tuple) ->
    list_to_tuple([spare_patch(Value, Copy) || Value <- tuple_to_list(Tuple)]);
spare_patch(List, Copy) when is_list(List) -> [spare_patch(Value, Copy) || Value <- List];
spare_patch(Value, _) ->
    Value.

runtime_spare_patch({attribute, L, module, _}, Runtime, _) ->
    {attribute, L, module, Runtime};
runtime_spare_patch({remote, L, {atom, A, 'albedo@runtime@boot'}, Function}, _, Boot) ->
    {remote, L, {atom, A, Boot}, Function};
runtime_spare_patch({function, L, spare_target, 0, _}, _, _) ->
    {function, L, spare_target, 0, [{clause, L, [], [], [{integer, L, 1}]}]};
runtime_spare_patch(Tuple, Runtime, Boot) when is_tuple(Tuple) ->
    list_to_tuple([runtime_spare_patch(Value, Runtime, Boot) || Value <- tuple_to_list(Tuple)]);
runtime_spare_patch(List, Runtime, Boot) when is_list(List) ->
    [runtime_spare_patch(Value, Runtime, Boot) || Value <- List];
runtime_spare_patch(Value, _, _) ->
    Value.

with_runtime_cleanup(Runtime, Workspace, Run) ->
    try
        Run()
    after
        kill_process(Runtime),
        albedo_runtime_test_support:cleanup_workspace(Workspace)
    end.

runtime_state(Owner) -> sys:get_state(Owner).

%% Reusable latch: callbacks announce arrival through the existing Note subject
%% and wait in their own mailbox. The test owns only the release address.
new_gate() ->
    Parent = self(),
    Pid = spawn(fun() ->
        Watch = monitor(process, Parent),
        Inbox = 'gleam@erlang@process':new_subject(),
        Parent ! {gate_ready, self(), Inbox},
        gate_loop(Inbox, Watch, false, [])
    end),
    receive
        {gate_ready, Pid, Inbox} -> Inbox
    end.

gate_loop(Inbox, Watch, Open, Waiters) ->
    Tag = element(3, Inbox),
    receive
        {Tag, {wait, Pid, Ref}} ->
            case Open of
                true ->
                    Pid ! {Ref, released},
                    gate_loop(Inbox, Watch, Open, Waiters);
                false ->
                    gate_loop(Inbox, Watch, Open, [{Pid, Ref} | Waiters])
            end;
        {Tag, nil} ->
            [Pid ! {Ref, released} || {Pid, Ref} <- Waiters],
            gate_loop(Inbox, Watch, true, []);
        {'DOWN', Watch, process, _, _} ->
            ok
    end.

await_gate(Inbox) ->
    Ref = make_ref(),
    Monitor = monitor(process, element(2, Inbox)),
    'gleam@erlang@process':send(Inbox, {wait, self(), Ref}),
    receive
        {Ref, released} ->
            demonitor(Monitor, [flush]),
            nil;
        {'DOWN', Monitor, process, _, _} ->
            error(gate_owner_stopped)
    after 20000 -> error(gate_not_released)
    end.

submitted_count(Owner) ->
    {messages, Messages} = process_info(Owner, messages),
    length([ok || {_, {submitted, _, _}} <- Messages]).

%% The call barrier runs after a cancellation notification from the same pool.
%% It establishes that the runtime processed it, without a scheduling sleep.
admission_barrier(Host) ->
    _ = 'albedo@runtime':admission_snapshot(Host),
    nil.

%% Resource death precedes the stop worker's result. Wait for the runtime to
%% settle that result before checking which compositions it still retains.
await_stopped(Host, Id) ->
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Host#runtime.subject),
    await_stopped_state(Owner, Id, erlang:monotonic_time(millisecond) + 5000).
await_stopped_state(Owner, Id, Deadline) ->
    State = sys:get_state(Owner),
    case maps:is_key(Id, State#state.stopping) of
        false ->
            nil;
        true ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive
                    after 1 -> ok
                    end,
                    await_stopped_state(Owner, Id, Deadline);
                false ->
                    error({stop_not_settled, Id})
            end
    end.

await_shutdown(Host) ->
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Host#runtime.subject),
    await_shutdown_state(Owner, erlang:monotonic_time(millisecond) + 5000).
await_shutdown_state(Owner, Deadline) ->
    State = sys:get_state(Owner),
    case State#state.shutdown of
        {some, _} ->
            nil;
        none ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_shutdown_state(Owner, Deadline);
                false -> error(shutdown_not_admitted)
            end
    end.

await_deferred(Host, Id) ->
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Host#runtime.subject),
    await_deferred_state(Owner, Id, erlang:monotonic_time(millisecond) + 5000).
await_deferred_state(Owner, Id, Deadline) ->
    State = sys:get_state(Owner),
    case maps:is_key(Id, State#state.deferred) of
        true ->
            nil;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_deferred_state(Owner, Id, Deadline);
                false -> error(deferred_request_not_admitted)
            end
    end.

%% Direct ingress must remain bounded even when a runtime cannot drain cleanup.
%% This isolates the reservation invariant from scheduler progress.
cleanup_anchor_bound() ->
    Process = 'gleam@erlang@process',
    Parent = self(),
    Runtime = spawn(fun() ->
        Parent ! {test_subject, Process:new_subject()},
        reservation_mailbox(Parent)
    end),
    Subject =
        receive
            {test_subject, S} -> S
        after 5000 -> error(no_subject)
        end,
    Pool = 'albedo@runtime@admission':start(
        Subject, fun(T, M) -> {submitted, T, M} end, fun(T) ->
            {cancel, T}
        end
    ),
    try
        Accepted = [
            Ticket
         || _ <- lists:seq(1, 512),
            {ok, Ticket} <- [
                'albedo@runtime@admission':submit(
                    Pool, preparation, <<"anchor">>, fun(_) -> prepare end, fun(_) -> nil end
                )
            ],
            begin
                'albedo@runtime@admission':required(Pool, <<"anchor">>, reset, fun() ->
                    reset
                end),
                'albedo@runtime@admission':cancel(Ticket),
                'albedo@runtime@admission':release(Ticket),
                true
            end
        ],
        Stats = 'albedo@runtime@admission':stats(Pool),
        true = length(Accepted) > 0 andalso length(Accepted) < 512,
        true = maps:get(<<"owned_reserved">>, Stats) =< length(Accepted),
        true = maps:get(<<"public_reserved">>, Stats) =:= length(Accepted),
        lists:foreach(
            fun(_) ->
                receive
                    {owned_cleanup, Cleanup} ->
                        'albedo@runtime@admission':complete(Cleanup, fun() -> nil end)
                after 5000 -> error(cleanup_not_forwarded)
                end
            end,
            Accepted
        ),
        {ok, New} = 'albedo@runtime@admission':submit(
            Pool, preparation, <<"after-cleanup">>, fun(_) -> prepare end, fun(_) -> nil end
        ),
        'albedo@runtime@admission':cancel(New),
        'albedo@runtime@admission':release(New),
        nil
    after
        exit(Runtime, kill),
        await_process('albedo@runtime@admission':owner(Pool))
    end.

%% The failure callback is a deterministic gate between claiming cancellation
%% and its remaining bookkeeping. Owner teardown must not escape as badarg.
teardown_during_cancel() ->
    Process = 'gleam@erlang@process',
    Parent = self(),
    Runtime = spawn(fun() ->
        Parent ! {test_subject, Process:new_subject()},
        receive
            stop -> ok
        end
    end),
    Subject =
        receive
            {test_subject, S} -> S
        after 5000 -> error(no_subject)
        end,
    Pool = 'albedo@runtime@admission':start(
        Subject, fun(T, M) -> {submitted, T, M} end, fun(T) ->
            {cancel, T}
        end
    ),
    {ok, Ticket} = 'albedo@runtime@admission':submit(
        Pool, preparation, <<"teardown">>, fun(_) -> prepare end, fun(_) ->
            Parent ! {cancel_entered, self()},
            receive
                release -> nil
            end
        end
    ),
    Caller = spawn(fun() ->
        Parent !
            {cancel_result, catch_result(fun() -> 'albedo@runtime@admission':cancel(Ticket) end)}
    end),
    try
        receive
            {cancel_entered, Caller} -> ok
        after 5000 -> error(cancel_not_entered)
        end,
        Owner = 'albedo@runtime@admission':owner(Pool),
        exit(Owner, kill),
        await_process(Owner),
        Caller ! release,
        receive
            {cancel_result, nil} -> nil;
            {cancel_result, Other} -> error({cancel_failed, Other})
        after 5000 -> error(cancel_not_returned)
        end
    after
        exit(Caller, kill),
        exit(Runtime, kill)
    end.

catch_result(Run) ->
    try
        Run()
    catch
        Class:Reason -> {Class, Reason}
    end.

await_cancelled(Pool) ->
    await_stat(Pool, cancelled, fun(N) -> N > 0 end, erlang:monotonic_time(millisecond) + 5000).
await_cleanup_credits(Pool, Count) ->
    await_stat(
        Pool, cleanup_credits, fun(N) -> N =:= Count end, erlang:monotonic_time(millisecond) + 5000
    ).
await_stat(Pool, Field, Ready, Deadline) ->
    Value = maps:get(atom_to_binary(Field), 'albedo@runtime@admission':stats(Pool)),
    case Ready(Value) of
        true ->
            nil;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive
                    after 1 -> ok
                    end,
                    await_stat(Pool, Field, Ready, Deadline);
                false ->
                    error({admission_stat_not_reached, Field, Value})
            end
    end.

reservation_mailbox(Parent) ->
    receive
        {_, {submitted, Ticket, reset}} ->
            Parent ! {owned_cleanup, Ticket},
            reservation_mailbox(Parent);
        stop ->
            ok;
        _ ->
            reservation_mailbox(Parent)
    end.
