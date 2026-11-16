%% Hold the real runtime actor still, as a kernel stop it runs inline would.
-module(albedo_runtime_stall_probe).
-export([
    suspend_json/0,
    resume_json/0,
    start/3,
    summary_json/1,
    wait_queued/1,
    wait_capture/0,
    announce/1,
    capture_lock_order/2
]).

runtime() ->
    [Runtime] = [
        Pid
     || Pid <- erlang:processes(),
        case proc_lib:get_label(Pid) of
            {albedo_runtime, _} -> true;
            _ -> false
        end
    ],
    Runtime.

%% sys calls acknowledge suspension/resumption of the real runtime owner.
suspend_json() ->
    ok = sys:suspend(runtime()),
    json:encode(#{suspended => true}).

resume_json() ->
    ok = sys:resume(runtime()),
    json:encode(#{resumed => true}).

start(Id, Kind, Path) ->
    {some, Session} = 'albedo@daemon@session':live(Id),
    spawn(fun() ->
        Outcome =
            case Kind of
                capture ->
                    'albedo@daemon@session':capture(Session);
                release ->
                    'gleam@otp@actor':call(
                        Session, 40000, fun(Reply) -> {release, Reply, false} end
                    );
                unload ->
                    'gleam@otp@actor':call(
                        Session,
                        30000,
                        fun(Reply) -> {unload, Reply} end
                    );
                awaited ->
                    Observe = 'gleam@otp@actor':call(
                        Session,
                        5000,
                        fun(Reply) -> {read_awaited, Reply} end
                    ),
                    Observe()
            end,
        write_marker(Path, iolist_to_binary(io_lib:format("~tp", [Outcome])))
    end),
    <<"started">>.

summary_json(Id) ->
    {some, Session} = 'albedo@daemon@session':live(Id),
    {ok, _} = albedo_process@actor_call:try_call(
        Session,
        1000,
        fun(Reply) -> {read_summary, Reply} end
    ),
    json:encode(#{responsive => true}).

announce(Id) ->
    {some, Session} = 'albedo@daemon@session':live(Id),
    'gleam@erlang@process':send(Session, kernel_jobs),
    <<"announced">>.

wait_queued(Tag) ->
    wait(fun() ->
        {messages, Messages} = process_info(runtime(), messages),
        lists:any(
            fun(Message) ->
                tagged(Message, Tag)
            end,
            Messages
        )
    end).

wait_capture() ->
    wait(fun() ->
        lists:any(
            fun(Pid) ->
                case process_info(Pid, current_stacktrace) of
                    {current_stacktrace, Stack} ->
                        lists:any(
                            fun({M, _, _, _}) -> M =:= 'albedo@harness@sdk@store@readers' end, Stack
                        ) andalso
                            lists:any(
                                fun({M, _, _, _}) ->
                                    M =:= 'albedo@daemon@session' orelse
                                        M =:= 'albedo@harness@runtime'
                                end,
                                Stack
                            );
                    _ ->
                        false
                end
            end,
            processes()
        )
    end).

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

capture_lock_order(Id, Path) ->
    {some, Session} = 'albedo@daemon@session':live(Id),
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
                                    M =:= 'albedo@harness@sdk@store@readers'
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
            {albedo_store_readers, Label} <- [proc_lib:get_label(Pid)]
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
    %% A shared reader pool deadlocks the mutation against the four loans here.
    [
        receive
            captured -> ok
        after 5000 ->
            exit(Owner, kill),
            error(capture_reader_lock_inversion)
        end
     || _ <- lists:seq(1, 4)
    ],
    ok = write_marker(Path, <<"captured">>),
    <<"captured">>.

%% Write a probe result privately, then publish it in one filesystem operation.
write_marker(Path, Contents) ->
    Temporary = <<Path/binary, ".", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    ok = file:write_file(Temporary, Contents),
    file:rename(Temporary, Path).
