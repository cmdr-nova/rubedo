-module(albedo_runtime_test_support).
-export([
    temporary_database/0,
    cleanup/1,
    temporary_workspace/0,
    cleanup_workspace/1,
    kernel_memory/1,
    catalog_does_not_block/3,
    catalog_forget_while_blocked/3,
    hold_preparation/2,
    capture_during_preparation/3
]).
temporary_workspace() ->
    Path = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "runtime-workspace-" ++ binary_to_list('albedo@harness@sdk@ids':random_hex(16))
    ),
    ok = file:make_dir(Path),
    unicode:characters_to_binary(Path).
cleanup_workspace(Path) ->
    _ = file:del_dir_r(Path),
    nil.
temporary_database() ->
    unicode:characters_to_binary(
        filename:join(
            os:getenv("TMPDIR", "/tmp"),
            "albedo-" ++ binary_to_list('albedo@harness@sdk@ids':random_hex(16)) ++ ".sqlite"
        )
    ).
cleanup(Path) ->
    lists:foreach(
        fun(Suffix) -> file:delete(<<Path/binary, Suffix/binary>>) end,
        [<<>>, <<"-wal">>, <<"-shm">>]
    ),
    _ = file:del_dir_r(<<Path/binary, ".backup">>),
    nil.

%% Retained ownership is what the driver keeps once it settles: after 100ms
%% without messages it hibernates, which compacts its heap to live data. The
%% barrier comes first so the settled state includes the open. A forced GC
%% after the barrier is not enough: the kernel's late frames, the delayed ack
%% and lazy module loads keep the driver working after its reply, and their
%% garbage, promoted past that GC, counted as ownership under load.
kernel_memory({session, _, _, Kernel, _, _, _, _, _}) ->
    _ = 'albedo@harness@kernel@driver':events(Kernel),
    settled_memory(Kernel, erlang:monotonic_time(millisecond) + 10000).

%% erlang:hibernate/0 keeps the caller as the current function, and the
%% driver's loop waits nowhere else: its receive runs in the selector FFI. One
%% process_info call samples the state, queue, and memory together, so a
%% message that wakes the driver cannot land between the check and the size.
settled_memory(Kernel, Deadline) ->
    Sample = erlang:process_info(
        Kernel, [status, current_function, message_queue_len, memory]
    ),
    case Sample of
        [
            {status, waiting},
            {current_function, {'albedo@harness@kernel@driver', loop, 1}},
            {message_queue_len, 0},
            {memory, Bytes}
        ] ->
            Bytes;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    settled_memory(Kernel, Deadline);
                false ->
                    erlang:error({kernel_driver_never_settled, Sample})
            end
    end.

%% A catalog worker waiting on the real ledger must not own the runtime loop.
catalog_does_not_block(Runtime, Home, Id) ->
    Store = 'albedo@harness@runtime':ledger(Runtime),
    Owner = 'albedo@harness@sdk@store':owner(Store),
    erlang:suspend_process(Owner),
    Parent = self(),
    Worker = spawn_link(fun() ->
        Result = 'albedo@harness@runtime':observe_catalog(Runtime, Home, Id),
        Parent ! {catalog_complete, self(), Result}
    end),
    try
        await_store_query(Owner, erlang:monotonic_time(millisecond) + 3000),
        Reader = spawn_link(fun() ->
            Loaded = 'albedo@harness@runtime':loaded_sessions(Runtime),
            Parent ! {loaded_complete, self(), Loaded}
        end),
        Responsive =
            receive
                {loaded_complete, Reader, _} -> true
            after 1000 -> false
            end,
        erlang:resume_process(Owner),
        Completed =
            receive
                {catalog_complete, Worker, {ok, _}} -> true;
                {catalog_complete, Worker, {error, _}} -> false
            after 10000 -> false
            end,
        {Responsive, Completed}
    after
        resume(Owner)
    end.

%% The catalog began against a prepared composition that is removed while its
%% discovery is held. Its eventual response must observe that newer ownership.
catalog_forget_while_blocked(Runtime, Home, Id) ->
    Store = 'albedo@harness@runtime':ledger(Runtime),
    Owner = 'albedo@harness@sdk@store':owner(Store),
    erlang:suspend_process(Owner),
    Parent = self(),
    Worker = spawn_link(fun() ->
        Result = 'albedo@harness@runtime':observe_catalog(Runtime, Home, Id),
        Parent ! {catalog_complete, self(), Result}
    end),
    try
        await_store_query(Owner, erlang:monotonic_time(millisecond) + 3000),
        'albedo@harness@runtime':forget_session(Runtime, Id),
        erlang:resume_process(Owner),
        receive
            {catalog_complete, Worker, Result} -> Result
        after 10000 -> error(catalog_did_not_complete)
        end
    after
        resume(Owner)
    end.

%% A body that already resumed Owner leaves nothing to resume.
resume(Owner) ->
    try
        erlang:resume_process(Owner)
    catch
        error:badarg -> false
    end.

await_store_query(Owner, Deadline) ->
    case process_info(Owner, message_queue_len) of
        {message_queue_len, N} when N > 0 -> ok;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive
                    after 10 -> ok
                    end,
                    await_store_query(Owner, Deadline);
                false ->
                    error(catalog_did_not_query_store)
            end
    end.

%% The real composition worker calls this context loader. Only an explicit
%% release lets it finish; no process state or runtime messages are injected.
hold_preparation(Parent, Workspace) ->
    Parent ! {preparation_held, self(), Workspace},
    receive
        release_preparation -> {ok, <<>>}
    after 20000 -> {error, <<"preparation release was not received">>}
    end.

capture_during_preparation(Runtime, Session, Requests) ->
    Parent = self(),
    %% Fixture startup follows peek_commands' deadline, not a latency assertion.
    Deadline = erlang:monotonic_time(millisecond) + 15000,
    %% Inspect only the public runtime handle's subject, never actor State.
    {ok, Owner} = 'gleam@erlang@process':subject_owner(element(2, Runtime)),
    Callers = [
        spawn(fun() ->
            Reply = 'gleam@erlang@process':new_subject(),
            Result =
                try
                    'albedo@harness@runtime':prepare_session_async(Runtime, Id, Workspace, fun(
                        Value
                    ) ->
                        'gleam@erlang@process':send(Reply, Value)
                    end),
                    Parent ! {preparation_submitted, self()},
                    case 'gleam@erlang@process':'receive'(Reply, 15000) of
                        {ok, Outcome} -> Outcome;
                        {error, _} -> {error, preparation_timed_out}
                    end
                catch
                    Class:Reason -> {error, {preparation_caller_failed, Class, Reason}}
                end,
            Parent ! {preparation_complete, self(), Result}
        end)
     || {Id, Workspace} <- Requests
    ],
    try
        await_preparation_requests(Callers, Owner, Deadline),
        %% All actual request sends precede this public owner roundtrip.
        _ = 'albedo@harness@runtime':loaded_sessions(Runtime),
        await_preparation_hold(Deadline),
        Captured = 'albedo@daemon@session':capture(Session),
        Completed = release_preparations(Callers, true),
        {Captured, Completed}
    catch
        Class:Reason:Stack ->
            %% Failure during setup must also release callbacks and drain callers.
            _ = release_preparations(Callers, true),
            erlang:raise(Class, Reason, Stack)
    end.

await_preparation_requests([], _Owner, _Deadline) ->
    ok;
await_preparation_requests(Callers, Owner, Deadline) ->
    receive
        {preparation_submitted, Caller} ->
            await_preparation_requests(lists:delete(Caller, Callers), Owner, Deadline);
        {preparation_complete, _, _} = Completion ->
            self() ! Completion,
            error({preparation_completed_before_admission, Completion})
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        error(preparation_request_was_not_sent)
    end.

await_preparation_hold(Deadline) ->
    receive
        {preparation_held, _, _} = Held ->
            %% Retain the hold so cleanup releases it after synchronous capture.
            self() ! Held;
        {preparation_complete, _, _} = Completion ->
            self() ! Completion,
            error({preparation_completed_before_context_hold, Completion})
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        error(preparation_context_did_not_start_before_call_deadline)
    end.

release_preparations([], Completed) ->
    Completed;
release_preparations(Callers, Completed) ->
    receive
        {preparation_held, Worker, _} ->
            Worker ! release_preparation,
            release_preparations(Callers, Completed);
        {preparation_complete, Caller, Result} ->
            Successful =
                case Result of
                    {ok, _} -> true;
                    _ -> false
                end,
            release_preparations(lists:delete(Caller, Callers), Completed andalso Successful);
        {trace, _, send, _, _} ->
            release_preparations(Callers, Completed)
    after 20000 -> false
    end.
