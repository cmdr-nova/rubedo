%% Deterministic fault placement for runtime ownership regressions. Every
%% function either holds a real process at a gate the test controls or reads
%% a fact from a live process; none of them injects runtime messages or
%% rewrites production modules.
-module(albedo_runtime_ownership_test_support).
-include_lib("albedo/include/albedo@harness@runtime@state_State.hrl").
-include_lib("albedo/include/albedo@harness@runtime@state_Runtime.hrl").

-export([
    suspend/1,
    resume/1,
    kernel_pid/1,
    rebind_caller/1,
    release_and_await_finished/3,
    unknown_spare_budget/0,
    gate_spare/1,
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
%% kernel owner's mailbox. Nothing else sends that call, so the mailbox
%% names the worker without guessing from spawn order.
rebind_caller(Kernel) ->
    await_rebind(Kernel, erlang:monotonic_time(millisecond) + 15000).

await_rebind(Kernel, Deadline) ->
    {messages, Messages} = process_info(Kernel, messages),
    case [From || {call, From, _Ref, {rebind, _Host}} <- Messages] of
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
    Process = 'gleam@erlang@process',
    erlang:trace_pattern(
        {Process, send, 2},
        [{['_', {finished, '_', '_', '_'}], [], [{return_trace}]}],
        [local]
    ),
    erlang:trace(Worker, true, [call, send, {tracer, self()}]),
    try
        Release(),
        Message =
            receive
                {trace, Worker, send, {_, {finished, _, _, _}} = Finished, Runtime} -> Finished
            after 15000 -> error(worker_result_not_sent)
            end,
        %% The send trace is emitted before the send finishes. Its function
        %% return is the barrier that the result has actually been enqueued.
        receive
            {trace, Worker, return_from, {Process, send, 2}, _} -> ok
        after 15000 -> error(worker_result_send_did_not_finish)
        end,
        {messages, Messages} = process_info(Runtime, messages),
        true = lists:member(Message, Messages),
        nil
    after
        erlang:trace(Worker, false, [call, send]),
        erlang:trace_pattern({Process, send, 2}, false, [local])
    end.

%% The real runtime admits a real monitored work item. Only interpreter
%% allocation is gated; the surrogate custodian has the existing runtime lifetime.
unknown_spare_budget() ->
    Boot = 'albedo@harness@runtime@boot',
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
    RuntimeSource = 'albedo@harness@runtime',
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
        catch Runtime:stop(Host),
        kill_process(Owner),
        persistent_term:erase({?MODULE, spare_controller}),
        erlang:trace_pattern({Copy, spare_abandoned, 2}, false, [local]),
        erlang:trace_pattern({Copy, spare_ready, 3}, false, [local]),
        code:delete(Runtime),
        code:purge(Runtime),
        code:delete(Copy),
        code:purge(Copy)
    end.

gate_spare(Runtime) ->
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
        continue -> {ok, {spare, Custodian}}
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
spare_patch({remote, L, {atom, A, albedo_python}, {atom, B, start_spare}}, _) ->
    {remote, L, {atom, A, ?MODULE}, {atom, B, gate_spare}};
spare_patch(Tuple, Copy) when is_tuple(Tuple) ->
    list_to_tuple([spare_patch(Value, Copy) || Value <- tuple_to_list(Tuple)]);
spare_patch(List, Copy) when is_list(List) -> [spare_patch(Value, Copy) || Value <- List];
spare_patch(Value, _) ->
    Value.

runtime_spare_patch({attribute, L, module, _}, Runtime, _) ->
    {attribute, L, module, Runtime};
runtime_spare_patch({remote, L, {atom, A, 'albedo@harness@runtime@boot'}, Function}, _, Boot) ->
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
