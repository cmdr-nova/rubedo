%% Fixed rows reserve payload storage before forwarding to the runtime. There
%% is no producer payload mailbox here: an atomic free-row replacement is the
%% admission point. The runtime and this owner die together.
-module(albedo_runtime_admission).
-export([
    start/3,
    submit/5,
    complete/2,
    cancel/1,
    live/1,
    release/1,
    bind/3,
    snapshot/1,
    retained/1,
    call_subject/6,
    required/4,
    retain_resources/2,
    own/2,
    owner/1,
    notice/2,
    running/3,
    running_ticket/1,
    stats/1,
    submit_subject/7,
    reserve_generation/3,
    release_generation/2,
    background/2,
    unknown_generation/2
]).
-record(slot, {
    key,
    gate,
    reference,
    requester,
    phase = queued,
    delivered = false,
    failed,
    message,
    bytes,
    id = undefined,
    generation = undefined,
    since,
    relay = undefined,
    order,
    owned = false,
    background_worker = undefined,
    background_monitor = undefined,
    anchor = undefined
}).
-define(SLOTS, 64).
-define(MAX_BYTES, 262144).

start(Subject, Envelope, Cancel) ->
    Parent = self(),
    Pid = spawn(fun() ->
        Table = ets:new(?MODULE, [public, set, {keypos, 2}, {write_concurrency, true}]),
        [
            ets:insert(Table, {slot, {Class, Index}, free})
         || Class <- [preparation, observation, lifecycle, control],
            Index <- lists:seq(1, ?SLOTS)
        ],
        [ets:insert(Table, {credit, {credit, Index}, free}) || Index <- lists:seq(1, ?SLOTS)],
        ets:insert(Table, [
            {counter, closing, false},
            {counter, cleanup_refused, 0},
            {counter, wake, false},
            {counter, refused, 0},
            {counter, cancelled, 0},
            {counter, completed, 0},
            {counter, max_payload, 0}
        ]),
        Pool = {pool, self(), Table, make_ref()},
        Parent ! {admission_ready, self(), Pool},
        {ok, Runtime} = 'gleam@erlang@process':subject_owner(Subject),
        proc_lib:set_label({albedo_runtime_admission, Runtime}),
        Monitor = monitor(process, Runtime),
        ets:insert(Table, {info, runtime, Runtime}),
        loop(Pool, Subject, Envelope, Cancel, Monitor, #{})
    end),
    receive
        {admission_ready, Pid, Pool} -> Pool
    end.

submit(Pool = {pool, _, Table, _}, Class, Id, Message, Failed) ->
    Bytes = retained_bytes({Id, Message, Failed}),
    try
        case ets:lookup_element(Table, closing, 3) of
            true ->
                {error, owner_stopped};
            false when Bytes > ?MAX_BYTES ->
                ets:update_counter(Table, refused, {3, 1}),
                {error, payload_too_large};
            false ->
                Gate = new_gate(),
                case reserve(Pool, Class, Id, Message, Failed, Bytes, Gate, 1) of
                    {error, overloaded} ->
                        ets:update_counter(Table, refused, {3, 1}),
                        {error, overloaded};
                    {ok, Accepted} ->
                        register_submission(Accepted, Class, Id, Bytes, Failed)
                end
        end
    catch
        error:badarg -> {error, owner_stopped}
    end.

register_submission(
    Accepted = {ticket, Pool = {pool, _, Table, _}, _, _, _}, Class, Id, Bytes, Failed
) ->
    try
        case ets:lookup_element(Table, closing, 3) of
            true ->
                owner_failed(Accepted, Failed);
            false ->
                case lookup(Accepted) of
                    {ok, Row} ->
                        case Class of
                            preparation when Id =/= <<>> ->
                                publish_epoch(Table, Id, Row#slot.order, Accepted);
                            _ ->
                                ok
                        end,
                        activate(Accepted);
                    missing ->
                        ok
                end,
                update_max(Table, max_payload, Bytes),
                wake(Pool)
        end
    catch
        error:badarg -> owner_failed(Accepted, Failed)
    end,
    {ok, Accepted}.

%% The terminal gate survives ETS teardown in the producer's ticket. A runtime
%% can die between the slot CAS and registration; that remains one accepted
%% owner-death outcome rather than an additional refusal callback.
owner_failed(Ticket, Failed) ->
    case claim(Ticket, 2) of
        true -> safely(Failed, <<"runtime owner stopped">>);
        false -> ok
    end,
    release(Ticket).

new_gate() ->
    Gate = atomics:new(2, [{signed, false}]),
    atomics:put(Gate, 2, 1),
    Gate.
claim({ticket, _, _, _, Gate}, Outcome) ->
    atomics:compare_exchange(Gate, 1, 0, Outcome) =:= ok.

reserve(_, _, _, _, _, _, _, Index) when Index > ?SLOTS -> {error, overloaded};
reserve(Pool = {pool, _, Table, _}, Class, Id, Message, Failed, Bytes, Gate, Index) ->
    Key = {Class, Index},
    Ref = make_ref(),
    Row = #slot{
        key = Key,
        gate = Gate,
        reference = Ref,
        requester = self(),
        failed = Failed,
        phase = reserved,
        message = Message,
        bytes = Bytes,
        id = Id,
        generation = Ref,
        order = erlang:unique_integer([monotonic, positive]),
        since = erlang:monotonic_time(microsecond)
    },
    case ets:select_replace(Table, [{{slot, Key, free}, [], [{const, Row}]}]) of
        1 -> {ok, {ticket, Pool, Key, Ref, Gate}};
        0 -> reserve(Pool, Class, Id, Message, Failed, Bytes, Gate, Index + 1)
    end.

wake({pool, Pid, Table, _}) ->
    try
        ets:select_replace(Table, [{{counter, wake, false}, [], [{const, {counter, wake, true}}]}])
    of
        1 -> Pid ! wake;
        0 -> ok
    catch
        error:badarg -> ok
    end.

increment(Table, Key) ->
    try
        ets:update_counter(Table, Key, {3, 1})
    catch
        error:badarg -> ok
    end.

loop(Pool = {pool, _, Table, _}, Subject, Envelope, Cancel, RuntimeMonitor, Watches) ->
    receive
        {'DOWN', RuntimeMonitor, process, _, _} ->
            finish_owner(Pool);
        {'DOWN', Watch, process, _, _} ->
            case maps:find(Watch, Watches) of
                {ok, Ticket} -> cancelled(Ticket, <<"requester stopped">>, false, Subject, Cancel);
                error -> background_down(Pool, Watch)
            end,
            loop(Pool, Subject, Envelope, Cancel, RuntimeMonitor, maps:remove(Watch, Watches));
        wake ->
            ets:insert(Table, {counter, wake, false}),
            Next = sweep(Pool, Subject, Envelope, Cancel, Watches),
            loop(Pool, Subject, Envelope, Cancel, RuntimeMonitor, Next)
    after 10 ->
        Next = sweep(Pool, Subject, Envelope, Cancel, Watches),
        loop(Pool, Subject, Envelope, Cancel, RuntimeMonitor, Next)
    end.

sweep(Pool, Subject, Envelope, Cancel, Watches) ->
    Current = lists:keysort(#slot.order, [R || {_, R} <- rows(Pool)]),
    Ordered = [{{ticket, Pool, R#slot.key, R#slot.reference, R#slot.gate}, R} || R <- Current],
    Live = maps:from_list([{Ticket, true} || {Ticket, _} <- Ordered]),
    Retained = maps:filter(
        fun(Watch, Ticket) ->
            case maps:is_key(Ticket, Live) of
                true ->
                    true;
                false ->
                    demonitor(Watch, [flush]),
                    false
            end
        end,
        Watches
    ),
    Watched = maps:from_list([{Ticket, true} || Ticket <- maps:values(Retained)]),
    lists:foldl(
        fun({Ticket, Row}, Acc) ->
            Next =
                case maps:is_key(Ticket, Watched) of
                    true -> Acc;
                    false -> Acc#{monitor(process, Row#slot.requester) => Ticket}
                end,
            case is_process_alive(Row#slot.requester) of
                false ->
                    cancelled(Ticket, <<"requester stopped">>, false, Subject, Cancel);
                true ->
                    case Row#slot.phase of
                        background ->
                            case lookup(Ticket) of
                                {ok, Full = #slot{phase = background}} ->
                                    start_background(Pool, Ticket, Full);
                                _ ->
                                    ok
                            end;
                        queued ->
                            forward(Ticket, Subject, Envelope);
                        cancelling ->
                            notify_cancel(Ticket, Subject, Cancel);
                        _ ->
                            ok
                    end
            end,
            Next
        end,
        Retained,
        Ordered
    ).

%% Repeated scans project metadata in ETS: callbacks and queued payloads are
%% copied only for forwarding or terminal delivery, not on every monitor sweep.
rows(Pool = {pool, _, Table, _}) ->
    Head = #slot{
        key = '$1',
        reference = '$2',
        requester = '$3',
        phase = '$4',
        delivered = '$5',
        bytes = '$6',
        id = '$7',
        generation = '$8',
        since = '$9',
        relay = '$10',
        order = '$11',
        owned = '$12',
        background_worker = '$13',
        background_monitor = '$14',
        gate = '$15',
        _ = '_'
    },
    Projection = Head#slot{failed = undefined, message = undefined},
    Metadata = ets:select(Table, [{Head, [], [{Projection}]}]),
    [{{ticket, Pool, Row#slot.key, Row#slot.reference, Row#slot.gate}, Row} || Row <- Metadata].

forward(Ticket, Subject, Envelope) ->
    case lookup(Ticket) of
        {ok, Row = #slot{phase = queued}} ->
            Forwarded = Row#slot{phase = forwarded, message = undefined},
            case replace(Ticket, Row, Forwarded) of
                true ->
                    'gleam@erlang@process':send(
                        Subject, Envelope(Ticket, (Row#slot.message)(Ticket))
                    );
                false ->
                    ok
            end;
        _ ->
            ok
    end.

notify_cancel(Ticket, Subject, Cancel) ->
    case lookup(Ticket) of
        {ok, Row = #slot{phase = cancelling}} ->
            case replace(Ticket, Row, Row#slot{phase = cancelling_notified}) of
                true -> 'gleam@erlang@process':send(Subject, Cancel(Ticket));
                false -> ok
            end;
        _ ->
            ok
    end.

lookup({ticket, {pool, _, Table, _}, Key, Ref, Gate}) ->
    try ets:lookup(Table, Key) of
        [Row = #slot{reference = Ref, gate = Gate}] -> {ok, Row};
        _ -> missing
    catch
        error:badarg -> missing
    end.

replace({ticket, {pool, _, Table, _}, _, _, _}, Old, New) ->
    try
        ets:select_replace(Table, [{Old, [], [{const, New}]}]) =:= 1
    catch
        error:badarg -> false
    end.

live(Ticket) ->
    case lookup(Ticket) of
        {ok, #slot{delivered = false}} -> true;
        _ -> false
    end.

complete(Ticket, Deliver) ->
    case lookup(Ticket) of
        {ok, Row = #slot{delivered = false}} ->
            case replace(Ticket, Row, Row#slot{delivered = true, phase = terminal}) of
                true ->
                    try
                        case claim(Ticket, 1) of
                            true -> Deliver();
                            false -> nil
                        end
                    after
                        release(Ticket)
                    end;
                false ->
                    complete(Ticket, Deliver)
            end;
        {ok, #slot{delivered = true}} ->
            release(Ticket);
        missing ->
            ok
    end,
    nil.

cancel(Ticket) ->
    fail(Ticket, <<"runtime request cancelled">>, true),
    nil.

fail(Ticket, Reason, Deliver) ->
    case lookup(Ticket) of
        {ok, Row = #slot{delivered = false}} ->
            case
                replace(Ticket, Row, Row#slot{
                    delivered = true, phase = cancelling, message = undefined
                })
            of
                true ->
                    {ticket, Pool = {pool, _, Table, _}, _, _, _} = Ticket,
                    increment(Table, cancelled),
                    case claim(Ticket, 2) andalso Deliver of
                        true -> safely(Row#slot.failed, Reason);
                        false -> ok
                    end,
                    wake(Pool),
                    true;
                false ->
                    fail(Ticket, Reason, Deliver)
            end;
        _ ->
            false
    end.

cancelled(Ticket, Reason, Deliver, Subject, Cancel) ->
    fail(Ticket, Reason, Deliver),
    notify_cancel(Ticket, Subject, Cancel).

%% A cleanup intent holds its preparation's slot even after the requester
%% withdraws. Gate slot 2 counts the producer and dependent cleanup intents.
%% A zero count cannot be acquired again, so cleanup racing release either
%% retains the original slot or joins the resource's coalesced settled intent.
acquire_anchor(Ticket = {ticket, _, _, _, Gate}) ->
    case atomics:get(Gate, 2) of
        0 ->
            undefined;
        Count ->
            case atomics:compare_exchange(Gate, 2, Count, Count + 1) of
                ok -> Ticket;
                _ -> acquire_anchor(Ticket)
            end
    end.

release_anchor(undefined) ->
    ok;
release_anchor(Ticket = {ticket, _, _, _, Gate}) ->
    case atomics:sub_get(Gate, 2, 1) of
        0 -> release(Ticket);
        _ -> ok
    end.

release(Ticket = {ticket, {pool, _, Table, _}, Key, _, Gate}) ->
    try
        case lookup(Ticket) of
            {ok, Row = #slot{owned = true}} ->
                case ets:select_delete(Table, [{Row, [], [true]}]) of
                    1 ->
                        finish_release(Table, Row),
                        release_anchor(Row#slot.anchor);
                    0 ->
                        release(Ticket)
                end;
            {ok, Row = #slot{phase = retained}} ->
                case atomics:get(Gate, 2) of
                    0 ->
                        case replace(Ticket, Row, {slot, Key, free}) of
                            true -> finish_release(Table, Row);
                            false -> release(Ticket)
                        end;
                    _ ->
                        ok
                end;
            {ok, Row} ->
                case
                    replace(Ticket, Row, Row#slot{
                        phase = retained, delivered = true, message = undefined, failed = undefined
                    })
                of
                    true -> release_anchor(Ticket);
                    false -> release(Ticket)
                end;
            missing ->
                ok
        end
    catch
        error:badarg -> ok
    end,
    nil.

finish_release(Table, Row) ->
    case Row#slot.relay of
        undefined -> ok;
        Relay -> Relay ! cancel
    end,
    increment(Table, completed).

bind(Ticket, Id, Generation) ->
    case lookup(Ticket) of
        {ok, Row} ->
            case replace(Ticket, Row, Row#slot{id = Id, generation = Generation}) of
                true -> ok;
                false -> bind(Ticket, Id, Generation)
            end;
        _ ->
            ok
    end,
    nil.

safely(Failed, Reason) ->
    try
        Failed(Reason)
    catch
        Class:Error -> logger:error("admission callback ~p:~p", [Class, Error])
    end.

snapshot(Pool) -> iolist_to_binary(json:encode(stats(Pool))).

stats(Pool = {pool, Owner, Table, _}) ->
    Current = rows(Pool),
    Now = erlang:monotonic_time(microsecond),
    #{
        reserved => length(Current),
        public_reserved => length([ok || {_, R} <- Current, not R#slot.owned]),
        cleanup_anchors => length([ok || {_, R} <- Current, R#slot.phase =:= retained]),
        owned_reserved => length([ok || {_, R} <- Current, R#slot.owned]),
        pool_mailbox => info(Owner, message_queue_len),
        pool_bytes => info(Owner, memory),
        table_bytes => ets:info(Table, memory) * erlang:system_info(wordsize),
        max_payload_bytes => ets:lookup_element(Table, max_payload, 3),
        cleanup_credits => length(ets:match_object(Table, {credit, '_', '_', '_'})) +
            length(ets:match_object(Table, {credit, '_', '_', '_', unknown})),
        unconfirmed_credits => length(ets:match_object(Table, {credit, '_', '_', '_', unknown})),
        cleanup_refused => ets:lookup_element(Table, cleanup_refused, 3),
        queued => length([
            ok
         || {_, R} <- Current, R#slot.phase =:= queued orelse R#slot.phase =:= forwarded
        ]),
        running => length([ok || {_, R} <- Current, R#slot.phase =:= running]),
        cancelling => length([
            ok
         || {_, R} <- Current,
            R#slot.phase =:= cancelling orelse R#slot.phase =:= cancelling_notified
        ]),
        retained_bytes => lists:sum([R#slot.bytes || {_, R} <- Current]),
        oldest_us => lists:max([0 | [Now - R#slot.since || {_, R} <- Current]]),
        refused => ets:lookup_element(Table, refused, 3),
        cancelled => ets:lookup_element(Table, cancelled, 3),
        completed => ets:lookup_element(Table, completed, 3)
    }.

%% An anchor reserves storage, but its producer already settled. Do not replay
%% or withdraw that completed request while dependent cleanup holds the slot.
retained(Ticket) ->
    case lookup(Ticket) of
        {ok, #slot{phase = retained}} -> false;
        {ok, _} -> true;
        missing -> false
    end.

%% One relay per reserved synchronous requester, never before reservation.
%% It watches requester and runtime, so timeout/death cannot strand the relay.
call_subject(Pool = {pool, Owner, _, _}, Class, Id, Message, Timeout, Failed) ->
    albedo_actor_call:with_reply(Owner, fun(Reply, Monitor) ->
        Requester = self(),
        Send = fun(Value) -> 'gleam@erlang@process':send(Reply, {ok, Value}) end,
        Build = fun(Ticket) ->
            subject_message(Pool, Requester, Ticket, Message, Send, infinity)
        end,
        case
            submit(Pool, Class, Id, Build, fun(Reason) ->
                'gleam@erlang@process':send(Reply, {error, Reason})
            end)
        of
            {error, Refusal} ->
                Failed(refusal(Refusal));
            {ok, Ticket} ->
                receive
                    {Monitor, {ok, Value}} ->
                        Value;
                    {Monitor, {error, Reason}} ->
                        Failed(Reason);
                    {'DOWN', Monitor, process, _, _} ->
                        Failed(<<"runtime admission owner stopped">>)
                after Timeout ->
                    fail(Ticket, <<"runtime request timed out">>, true),
                    receive
                        {Monitor, {ok, Value}} -> Value;
                        {Monitor, {error, Reason}} -> Failed(Reason)
                    after 0 -> Failed(<<"runtime request timed out">>)
                    end
                end
        end
    end).

set_relay(Ticket, Relay) ->
    case lookup(Ticket) of
        {ok, #slot{delivered = true}} ->
            Relay ! cancel;
        {ok, Row} ->
            case replace(Ticket, Row, Row#slot{relay = Relay}) of
                true -> ok;
                false -> set_relay(Ticket, Relay)
            end;
        missing ->
            Relay ! cancel
    end.

refusal(overloaded) -> <<"runtime admission is full">>;
refusal(payload_too_large) -> <<"runtime request exceeds the admission payload budget">>;
refusal(owner_stopped) -> <<"runtime owner is unavailable">>.

relay_wait(Ticket, Send, Inbox, Watch, PoolWatch, RuntimeWatch, Deadline) ->
    receive
        {Tag, Value} when Tag =:= element(3, Inbox) -> complete(Ticket, fun() -> Send(Value) end);
        {'DOWN', Watch, process, _, _} ->
            fail(Ticket, <<"requester stopped">>, false),
            relay_wait(Ticket, Send, Inbox, undefined, PoolWatch, RuntimeWatch, infinity);
        {'DOWN', RuntimeWatch, process, _, _} ->
            fail(Ticket, <<"runtime owner stopped">>, true),
            release(Ticket);
        {'DOWN', PoolWatch, process, _, _} ->
            ok;
        cancel ->
            ok
    after remaining(Deadline) ->
        fail(Ticket, <<"runtime request timed out">>, true),
        relay_wait(Ticket, Send, Inbox, Watch, PoolWatch, RuntimeWatch, infinity)
    end.

remaining(infinity) -> infinity;
remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

required(Pool = {pool, Owner, Table, _}, Id, Kind, Message) ->
    try ets:lookup(Table, {epoch, Id}) of
        [{epoch, _, _, Preparation}] ->
            Anchor = acquire_anchor(Preparation),
            case Anchor =/= undefined orelse ets:member(Table, {resource, Id}) of
                false ->
                    ok;
                true ->
                    Epoch =
                        case Anchor of
                            undefined -> settled;
                            {ticket, _, _, Reference, _} -> Reference
                        end,
                    Row = #slot{
                        key = {owned, Id, Epoch, Kind},
                        gate = new_gate(),
                        reference = make_ref(),
                        requester = Owner,
                        failed = fun(_) -> nil end,
                        message = fun(_) -> Message() end,
                        bytes = retained_bytes(Message),
                        id = Id,
                        generation = Epoch,
                        since = erlang:monotonic_time(microsecond),
                        order = erlang:unique_integer([monotonic, positive]),
                        owned = true,
                        anchor = Anchor
                    },
                    case ets:insert_new(Table, Row) of
                        true -> wake(Pool);
                        false -> release_anchor(Anchor)
                    end
            end;
        [] ->
            ok
    catch
        error:badarg -> ok
    end,
    nil.

%% Epoch records exist only for retained resources or admitted work. A producer
%% reservation races this scan safely: a present row keeps its epoch alive.
own({pool, _, Table, _}, Id) ->
    ets:insert(Table, {resource, {resource, Id}, true}),
    nil.

retain_resources(Pool = {pool, _, Table, _}, Ids) ->
    Retained = maps:from_list([{Id, true} || Id <- Ids]),
    [
        ets:delete_object(Table, Row)
     || Row = {resource, {resource, Id}, _} <- ets:match_object(Table, {resource, '_', '_'}),
        not maps:is_key(Id, Retained)
    ],
    [
        prune_epoch(Pool, Row)
     || Row = {epoch, _, _, _} <- ets:match_object(Table, {epoch, '_', '_', '_'})
    ],
    nil.

prune_epoch(Pool = {pool, _, Table, _}, Row = {epoch, {epoch, Id}, _, _}) ->
    case
        ets:member(Table, {resource, Id}) orelse
            lists:any(fun({_, R}) -> R#slot.id =:= Id end, rows(Pool))
    of
        true -> ok;
        false -> ets:delete_object(Table, Row)
    end.

owner({pool, Owner, _, _}) -> Owner.

notice(Pool = {pool, Owner, Table, _}, Message) ->
    try
        Row = #slot{
            key = notice,
            gate = new_gate(),
            reference = make_ref(),
            requester = Owner,
            failed = fun(_) -> nil end,
            message = fun(_) -> Message() end,
            bytes = retained_bytes(Message),
            since = erlang:monotonic_time(microsecond),
            order = erlang:unique_integer([monotonic, positive]),
            owned = true
        },
        _ = ets:insert_new(Table, Row),
        wake(Pool)
    catch
        error:badarg -> ok
    end,
    nil.

running(Pool, Id, Generation) ->
    [
        running_ticket(Ticket)
     || {Ticket, R} <- rows(Pool),
        R#slot.id =:= Id,
        R#slot.generation =:= Generation
    ],
    nil.

running_ticket(Ticket) ->
    case lookup(Ticket) of
        {ok, Row = #slot{phase = forwarded}} ->
            case replace(Ticket, Row, Row#slot{phase = running}) of
                true -> ok;
                false -> running_ticket(Ticket)
            end;
        _ ->
            ok
    end,
    nil.

%% Include off-heap backing binaries, including a large parent's tiny slice.
%% Repeated references may be counted twice; this is a conservative budget.
retained_bytes(Term) -> erts_debug:flat_size(Term) * erlang:system_info(wordsize) + binaries(Term).
binaries(Term) when is_binary(Term) -> binary:referenced_byte_size(Term);
binaries(Term) when is_list(Term) -> binaries_list(Term);
binaries(Term) when is_tuple(Term) -> binaries_list(tuple_to_list(Term));
binaries(Term) when is_map(Term) -> binaries_list(maps:to_list(Term));
binaries(Term) when is_function(Term) ->
    {env, Env} = erlang:fun_info(Term, env),
    binaries_list(Env);
binaries(_) ->
    0.
binaries_list([]) -> 0;
binaries_list([Head | Tail]) -> binaries(Head) + binaries(Tail);
binaries_list(Other) -> binaries(Other).

info(Owner, Key) ->
    case process_info(Owner, Key) of
        {Key, Value} -> Value;
        undefined -> 0
    end.
update_max(Table, Key, Value) ->
    [{counter, Key, Previous}] = ets:lookup(Table, Key),
    case Value > Previous of
        false ->
            ok;
        true ->
            case
                ets:select_replace(Table, [
                    {{counter, Key, Previous}, [], [{const, {counter, Key, Value}}]}
                ])
            of
                1 -> ok;
                0 -> update_max(Table, Key, Value)
            end
    end.

subject_message(Pool, Requester, Ticket, Message, Send, Deadline) ->
    Owner = owner(Pool),
    Relay = spawn(fun() ->
        Watch = monitor(process, Requester),
        PoolWatch = monitor(process, Owner),
        {pool, _, Table, _} = Pool,
        Runtime = ets:lookup_element(Table, runtime, 3),
        proc_lib:set_label({albedo_runtime_reply, Runtime}),
        RuntimeWatch = monitor(process, Runtime),
        Inbox = 'gleam@erlang@process':new_subject(),
        Owner ! {relay_ready, self(), Inbox},
        relay_wait(Ticket, Send, Inbox, Watch, PoolWatch, RuntimeWatch, Deadline)
    end),
    receive
        {relay_ready, Relay, Inbox} ->
            set_relay(Ticket, Relay),
            Message(Inbox)
    end.

submit_subject(Pool, Class, Id, Message, Timeout, Answer, Failed) ->
    Requester = self(),
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    Build = fun(Ticket) -> subject_message(Pool, Requester, Ticket, Message, Answer, Deadline) end,
    submit(Pool, Class, Id, Build, Failed).

activate(Ticket) ->
    case lookup(Ticket) of
        {ok, Row = #slot{phase = reserved}} ->
            case replace(Ticket, Row, Row#slot{phase = queued}) of
                true -> ok;
                false -> activate(Ticket)
            end;
        _ ->
            ok
    end.

publish_epoch(Table, Id, Order, Ref) ->
    Row = {epoch, {epoch, Id}, Order, Ref},
    case ets:insert_new(Table, Row) of
        true ->
            ok;
        false ->
            case ets:lookup(Table, {epoch, Id}) of
                [Previous = {epoch, _, Earlier, _}] when Earlier < Order ->
                    case ets:select_replace(Table, [{Previous, [], [{const, Row}]}]) of
                        1 -> ok;
                        0 -> publish_epoch(Table, Id, Order, Ref)
                    end;
                [_] ->
                    ok;
                [] ->
                    publish_epoch(Table, Id, Order, Ref)
            end
    end.

%% Replies sent by the runtime precede its DOWN signal to each relay. Let the
%% relay choose that ordering while keeping ETS alive; failing it here would
%% race an already-sent successful shutdown reply.
finish_owner(Pool = {pool, _, Table, _}) ->
    ets:insert(Table, {counter, closing, true}),
    Relays = lists:foldl(
        fun({Ticket, Row}, Acc) ->
            case Row#slot.background_worker of
                undefined -> ok;
                Worker -> exit(Worker, kill)
            end,
            case Row#slot.relay of
                undefined ->
                    fail(Ticket, <<"runtime owner stopped">>, true),
                    Acc;
                Pid ->
                    Acc#{monitor(process, Pid) => Ticket}
            end
        end,
        #{},
        rows(Pool)
    ),
    drain_relays(Relays).

drain_relays(Relays) when map_size(Relays) =:= 0 -> ok;
drain_relays(Relays) ->
    receive
        {'DOWN', Watch, process, _, _} ->
            case maps:take(Watch, Relays) of
                {Ticket, Remaining} ->
                    fail(Ticket, <<"runtime reply relay stopped">>, true),
                    release(Ticket),
                    drain_relays(Remaining);
                error ->
                    drain_relays(Relays)
            end
    end.

reserve_generation({pool, _, Table, _}, Id, Generation) ->
    case
        ets:match_object(Table, {credit, '_', '_', Generation}) =/= [] orelse
            ets:match_object(Table, {credit, '_', '_', Generation, unknown}) =/= []
    of
        true -> true;
        false -> take_credit(Table, Id, Generation, 1)
    end.

take_credit(Table, _, _, Index) when Index > ?SLOTS ->
    ets:update_counter(Table, cleanup_refused, {3, 1}),
    false;
take_credit(Table, Id, Generation, Index) ->
    Key = {credit, Index},
    case
        ets:select_replace(Table, [
            {{credit, Key, free}, [], [{const, {credit, Key, Id, Generation}}]}
        ])
    of
        1 -> true;
        0 -> take_credit(Table, Id, Generation, Index + 1)
    end.

release_generation({pool, _, Table, _}, Generation) ->
    [
        ets:select_replace(Table, [{Row, [], [{const, {credit, Key, free}}]}])
     || Row = {credit, Key, _, _Found} <- ets:match_object(Table, {credit, '_', '_', Generation})
    ],
    nil.

%% Recovery has one runtime-lifetime producer, reserved before spawning. Its
%% per-record Reattach calls still use ordinary requester/worker admission.
background(Pool = {pool, Owner, Table, _}, Run) ->
    try
        Bytes = retained_bytes(Run),
        case Bytes > ?MAX_BYTES of
            true ->
                {error, payload_too_large};
            false ->
                Ref = make_ref(),
                Row = #slot{
                    key = recovery,
                    gate = new_gate(),
                    reference = Ref,
                    requester = Owner,
                    phase = background,
                    failed = fun(_) -> nil end,
                    message = Run,
                    bytes = Bytes,
                    since = erlang:monotonic_time(microsecond),
                    order = erlang:unique_integer([monotonic, positive]),
                    owned = true
                },
                case ets:insert_new(Table, Row) of
                    true ->
                        wake(Pool),
                        {ok, {ticket, Pool, recovery, Ref, Row#slot.gate}};
                    false ->
                        case recovery_ticket(Pool) of
                            {ok, Existing} -> {ok, Existing};
                            {error, missing} -> background(Pool, Run)
                        end
                end
        end
    catch
        error:badarg -> {error, owner_stopped}
    end.

recovery_ticket(Pool = {pool, _, Table, _}) ->
    case ets:lookup(Table, recovery) of
        [Row = #slot{reference = Ref}] -> {ok, {ticket, Pool, recovery, Ref, Row#slot.gate}};
        [] -> {error, missing}
    end.

start_background(_Pool, Ticket, Row) ->
    {Worker, Monitor} = spawn_monitor(fun() ->
        receive
            begin_recovery ->
                try
                    (Row#slot.message)()
                after
                    complete(Ticket, fun() -> nil end)
                end
        end
    end),
    case
        replace(Ticket, Row, Row#slot{
            phase = running,
            message = undefined,
            background_worker = Worker,
            background_monitor = Monitor
        })
    of
        true -> Worker ! begin_recovery;
        false -> exit(Worker, kill)
    end.

background_down(Pool, Watch) ->
    [
        begin
            fail(Ticket, <<"runtime recovery producer stopped">>, true),
            release(Ticket)
        end
     || {Ticket, R} <- rows(Pool), R#slot.background_monitor =:= Watch
    ],
    ok.

%% No result names resources allocated before a preparation worker died.
%% Keep that finite credit unknown until runtime exit rather than inventing
%% proof that every extension's external cleanup has completed.
unknown_generation({pool, _, Table, _}, Generation) ->
    [
        ets:select_replace(Table, [{Row, [], [{const, {credit, Key, Id, Generation, unknown}}]}])
     || Row = {credit, Key, Id, _Found} <- ets:match_object(Table, {credit, '_', '_', Generation})
    ],
    nil.
