%% Hold a session's dependencies still and check its actor keeps answering.
%% `sys:suspend` holds the runtime actor as a kernel stop it runs inline
%% would; the calls below use the session's internal messages, which only an
%% in-process test can send.
-module(albedo_session_stall).
-export([
    suspend/1,
    resume/1,
    start/3,
    responsive/1,
    wait_queued/2,
    announce/1,
    hold_readers/1,
    release_readers/1,
    wait_capture/0,
    capture_lock_order/2,
    summary_behind/2
]).

suspend(Pid) ->
    ok = sys:suspend(Pid),
    nil.

resume(Pid) ->
    ok = sys:resume(Pid),
    nil.

%% Run one actor operation off the test process and send its outcome to
%% `Reply`, a Gleam subject.
start(Session, Kind, Reply) ->
    spawn(fun() ->
        Outcome =
            case Kind of
                capture ->
                    'albedo@session':capture(Session);
                unload ->
                    'gleam@otp@actor':call(
                        Session, 30000, fun(R) -> {unload, R} end
                    );
                release ->
                    'gleam@otp@actor':call(
                        Session, 40000, fun(R) -> {release, R, false} end
                    );
                awaited ->
                    Observe = 'gleam@otp@actor':call(
                        Session, 5000, fun(R) -> {read_awaited, R} end
                    ),
                    Observe()
            end,
        'gleam@erlang@process':send(Reply, iolist_to_binary(io_lib:format("~tp", [Outcome])))
    end),
    nil.

%% With the actor suspended, wait for a message tagged `Tag` in its mailbox,
%% queue a summary read behind it, resume the actor, and return that read.
summary_behind(Session, Tag) ->
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Session),
    <<"queued">> = wait_queued(Owner, Tag),
    Parent = self(),
    spawn(fun() -> Parent ! {summary_behind, 'albedo@session':summary(Session)} end),
    <<"queued">> = wait_queued(Owner, read_summary),
    ok = sys:resume(Owner),
    receive
        {summary_behind, Summary} -> Summary
    after 30000 -> error(summary_not_answered)
    end.

%% Whether the actor answers a summary read within a second.
responsive(Session) ->
    case
        albedo_process@actor_call:try_call(
            Session, 1000, fun(Reply) -> {read_summary, Reply} end
        )
    of
        {ok, _} -> true;
        _ -> false
    end.

%% Wait until a message tagged `Tag` waits in `Pid`'s mailbox.
wait_queued(Pid, Tag) ->
    wait(fun() ->
        {messages, Messages} = process_info(Pid, messages),
        lists:any(fun(Message) -> tagged(Message, Tag) end, Messages)
    end).

%% Occupy every reader in `Ledger`'s pool with an open snapshot until
%% `release_readers` is called on the returned gate.
hold_readers(Ledger) ->
    Parent = self(),
    Gate = spawn(fun() ->
        Self = self(),
        _ = [
            spawn(fun() ->
                'albedo_sdk@store':snapshot(Ledger, fun(_) ->
                    Self ! {entered, self()},
                    receive
                        release -> nil
                    after 60000 -> nil
                    end
                end)
            end)
         || _ <- lists:seq(1, 4)
        ],
        %% The callback may run in a pool process; release where it runs.
        Readers = [
            receive
                {entered, Reader} -> Reader
            end
         || _ <- lists:seq(1, 4)
        ],
        Parent ! {readers_held, self()},
        receive
            release -> [Reader ! release || Reader <- Readers]
        end
    end),
    receive
        {readers_held, Gate} -> Gate
    after 10000 -> error(readers_not_held)
    end.

release_readers(Gate) ->
    Gate ! release,
    nil.

%% Wait until a session or runtime call waits for a reader.
wait_capture() ->
    wait(fun() ->
        lists:any(
            fun(Pid) ->
                case process_info(Pid, current_stacktrace) of
                    {current_stacktrace, Stack} ->
                        Modules = [M || {M, _, _, _} <- Stack],
                        lists:member(albedo_sqlite@readers, Modules) andalso
                            (lists:member('albedo@session', Modules) orelse
                                lists:member('albedo@runtime', Modules));
                    _ ->
                        false
                end
            end,
            processes()
        )
    end).

announce(Session) ->
    'gleam@erlang@process':send(Session, kernel_jobs),
    nil.

wait(Ready) -> wait(Ready, erlang:monotonic_time(millisecond) + 10000).
wait(Ready, Deadline) ->
    case Ready() of
        true ->
            <<"queued">>;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive
                    after 10 -> wait(Ready, Deadline)
                    end;
                false -> error(operation_not_queued)
            end
    end.

tagged({required_reset, _}, reset) ->
    true;
tagged({required_forget, _}, forget) ->
    true;
tagged(Message, Tag) when is_tuple(Message) ->
    element(1, Message) =:= Tag orelse
        lists:any(fun(Value) -> tagged(Value, Tag) end, tuple_to_list(Message));
tagged(_, _) ->
    false.

%% `Home` names the harness's home: only its store's reader pools count, as
%% other tests' runtimes start and stop in the same VM.
capture_lock_order(Session, Home) ->
    Own = filename:basename(Home),
    {ok, Owner} = 'gleam@erlang@process':subject_owner(Session),
    Captures = [
        begin
            {ok, Observe} = 'gleam@otp@actor':call(
                Session,
                5000,
                fun(Reply) -> {read_capture, Reply} end
            ),
            Observe
        end
     || _ <- lists:seq(1, 4)
    ],
    ok = sys:suspend(Owner),
    try
        %% This mutation is ahead of CaptureIn and snapshots ordinary readers.
        'gleam@erlang@process':send(Session, kernel_jobs),
        Parent = self(),
        Workers = [
            spawn(fun() ->
                {ok, _} = Observe(),
                Parent ! captured
            end)
         || Observe <- Captures
        ],
        <<"queued">> = wait(fun() ->
            lists:all(
                fun(Pid) ->
                    case process_info(Pid, current_stacktrace) of
                        {current_stacktrace, Stack} ->
                            lists:any(
                                fun({M, _, _, _}) ->
                                    M =:= albedo_sqlite@readers
                                end,
                                Stack
                            );
                        _ ->
                            false
                    end
                end,
                Workers
            )
        end),
        Admissions = [
            {Pid, Label}
         || Pid <- processes(),
            {albedo_sqlite_readers, Label} <- [proc_lib:get_label(Pid)],
            binary:match(Label, Own) =/= nomatch
        ],
        %% Every queued read is dispatched before this admission-owner barrier.
        [_ = sys:get_state(Pid) || {Pid, _} <- Admissions],
        LoanCount =
            case
                lists:any(
                    fun({_, Label}) ->
                        binary:last(Label) =:= $1
                    end,
                    Admissions
                )
            of
                true -> 1;
                false -> 4
            end,
        <<"queued">> = wait(fun() ->
            {messages, Messages} = process_info(Owner, messages),
            length([M || M <- Messages, tagged(M, capture_in)]) =:= LoanCount
        end)
    after
        ok = sys:resume(Owner)
    end,
    %% A shared reader pool deadlocks the mutation against the four loans here,
    %% and a deadlock never finishes, so the wait only has to outlast a slow
    %% host: the loans take turns on one connection, each through the actor,
    %% and four took over 5 s on a contended CI runner.
    Deadline = erlang:monotonic_time(millisecond) + 60000,
    [
        receive
            captured -> ok
        after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            Stack = process_info(Owner, current_stacktrace),
            exit(Owner, kill),
            error({capture_reader_lock_inversion, Stack})
        end
     || _ <- lists:seq(1, 4)
    ],
    <<"captured">>.
