%% Bounded subscriber queues. Publishers admit directly into ETS; subscriber
%% mailboxes carry only a coalesced wake, never event payloads.
-module(albedo_bus).
-export([
    subscribe_filtered/3,
    unsubscribe/1,
    filter_revision/1,
    set_filter/3,
    drain/1,
    rearm/2,
    publish/1,
    publish_invalidate/2,
    publish_activity/2,
    publish_mail/3,
    has_subscribers/0,
    mark_running/2,
    running/1,
    forget/2,
    register_progress/3,
    progress/2
]).

-define(TABLE, albedo_bus).
-define(QUEUES, albedo_bus_queues).
-define(EVENT_LIMIT, 256).
-define(BYTE_LIMIT, 1048576).
-define(CAS_ATTEMPTS, 32).

subscribe_filtered(Owner, Notify, Sessions) ->
    Filter = {0, maps:from_keys(Sessions, true)},
    Ref = make_ref(),
    Control = atomics:new(2, [{signed, false}]),
    Caller = self(),
    {Watcher, Started} = spawn_monitor(fun() ->
        Monitor = erlang:monitor(process, Owner),
        albedo_registry:register(?QUEUES, Ref, {queue:new(), 0, 0, false}),
        albedo_registry:register(?TABLE, Ref, {Owner, Notify, Control, Filter}),
        Caller ! {Ref, ready},
        receive
            {'DOWN', Monitor, process, Owner, _} ->
                ets:delete(?TABLE, Ref),
                ets:delete(?QUEUES, Ref);
            stop ->
                erlang:demonitor(Monitor, [flush])
        end
    end),
    receive
        {Ref, ready} -> erlang:demonitor(Started, [flush]);
        {'DOWN', Started, process, Watcher, Reason} -> error({subscription_failed, Reason})
    end,
    {Ref, Watcher}.

unsubscribe({Ref, Watcher}) ->
    ets:delete(?TABLE, Ref),
    ets:delete(?QUEUES, Ref),
    Watcher ! stop,
    nil.

has_subscribers() ->
    case ets:info(?TABLE, size) of
        Size when is_integer(Size), Size > 0 -> true;
        _ -> false
    end.

publish(Event) ->
    case ets:whereis(?TABLE) of
        undefined ->
            nil;
        _ ->
            lists:foreach(
                fun({Ref, {_Owner, Notify, Control, _Filter}}) ->
                    admit(Ref, Event, byte_size(Event), true, Notify, Control, ?CAS_ATTEMPTS)
                end,
                ets:tab2list(?TABLE)
            ),
            nil
    end.

%% An invalidation names sessions whose next events a subscriber must not miss
%% while its own refresh is still reading the database: they join every filter
%% as the invalidation is published, and the refresh later replaces the filter
%% with the collection's exact members.
publish_invalidate(Event, Sessions) ->
    case ets:whereis(?TABLE) of
        undefined ->
            nil;
        _ ->
            lists:foreach(
                fun({Ref, {_Owner, Notify, Control, _Filter}}) ->
                    widen_filter(Ref, Sessions, Notify, Control, ?CAS_ATTEMPTS),
                    admit(Ref, Event, byte_size(Event), true, Notify, Control, ?CAS_ATTEMPTS)
                end,
                ets:tab2list(?TABLE)
            ),
            nil
    end.

widen_filter(Ref, _Sessions, Notify, Control, 0) ->
    overflow(Ref, Notify, Control);
widen_filter(Ref, Sessions, Notify, Control, Attempts) ->
    case ets:lookup(?TABLE, Ref) of
        [{Ref, {Owner, Notify, Control, {Revision, Filter}} = Previous}] ->
            Wider = lists:foldl(fun(Session, Kept) -> Kept#{Session => true} end, Filter, Sessions),
            Next = {Owner, Notify, Control, {Revision + 1, Wider}},
            Replaced = ets:select_replace(?TABLE, [
                {{Ref, '$1'}, [{'=:=', '$1', {const, Previous}}], [{const, {Ref, Next}}]}
            ]),
            case Replaced of
                1 -> ok;
                _ -> widen_filter(Ref, Sessions, Notify, Control, Attempts - 1)
            end;
        [] ->
            ok
    end.

%% Capture before reading the collection, not after. An invalidation that
%% widens the filter during that read must survive its stale result.
filter_revision({Ref, _Watcher}) ->
    case ets:lookup(?TABLE, Ref) of
        [{Ref, {_, _, _, {Revision, _}}}] -> Revision;
        [] -> -1
    end.

%% A later queued invalidation will refresh skipped results. A CAS cannot
%% recreate a subscription removed while the collection was being read.
set_filter({Ref, _Watcher}, Revision, Sessions) ->
    case ets:lookup(?TABLE, Ref) of
        [{Ref, {Owner, Notify, Control, {Revision, _}} = Previous}] ->
            Next = {Owner, Notify, Control, {Revision + 1, maps:from_keys(Sessions, true)}},
            ets:select_replace(?TABLE, [
                {{Ref, '$1'}, [{'=:=', '$1', {const, Previous}}], [{const, {Ref, Next}}]}
            ]);
        _ ->
            ok
    end,
    nil.

publish_activity(Session, Event) ->
    case ets:whereis(?TABLE) of
        undefined ->
            nil;
        _ ->
            lists:foreach(
                fun({Ref, {_Owner, Notify, Control, {_Revision, Filter}}}) ->
                    case maps:is_key(Session, Filter) of
                        true ->
                            admit(
                                Ref, Event, byte_size(Event), false, Notify, Control, ?CAS_ATTEMPTS
                            );
                        false ->
                            ok
                    end
                end,
                ets:tab2list(?TABLE)
            ),
            nil
    end.

%% Mail crossing the selected scope remains visible at both ends; unrelated
%% mail never consumes a filtered subscriber's bounded queue.
publish_mail(Sender, Recipient, Event) ->
    case ets:whereis(?TABLE) of
        undefined ->
            nil;
        _ ->
            lists:foreach(
                fun({Ref, {_Owner, Notify, Control, {_Revision, Filter}}}) ->
                    Interested =
                        maps:is_key(Recipient, Filter) orelse
                            case Sender of
                                {some, Id} -> maps:is_key(Id, Filter);
                                _ -> false
                            end,
                    case Interested of
                        true ->
                            admit(
                                Ref, Event, byte_size(Event), false, Notify, Control, ?CAS_ATTEMPTS
                            );
                        false ->
                            ok
                    end
                end,
                ets:tab2list(?TABLE)
            ),
            nil
    end.

%% Invalidates marks a batch that requires a collection refresh, so a drain
%% reports it without decoding the encoded events.
admit(Ref, Event, Size, Invalidates, Notify, Control, Attempts) ->
    case atomics:get(Control, 1) of
        1 ->
            ok;
        0 when Attempts == 0 -> overflow(Ref, Notify, Control);
        0 ->
            case ets:lookup(?QUEUES, Ref) of
                [] ->
                    ok;
                [{Ref, {Queue, Count, Bytes, Invalidated} = Previous}] ->
                    case Count + 1 > ?EVENT_LIMIT orelse Bytes + Size > ?BYTE_LIMIT of
                        true ->
                            case replace_queue(Ref, Previous, Previous) of
                                true ->
                                    overflow(Ref, Notify, Control);
                                false ->
                                    admit(
                                        Ref, Event, Size, Invalidates, Notify, Control, Attempts - 1
                                    )
                            end;
                        false ->
                            Next = {
                                queue:in(Event, Queue),
                                Count + 1,
                                Bytes + Size,
                                Invalidated orelse Invalidates
                            },
                            case replace_queue(Ref, Previous, Next) of
                                true ->
                                    wake(Notify, Control);
                                false ->
                                    admit(
                                        Ref, Event, Size, Invalidates, Notify, Control, Attempts - 1
                                    )
                            end
                    end
            end
    end.

%% The separate atomic latch makes overload finite even under competing
%% publishers. A stale CAS can only replace an existing row, so deletion
%% prevents an in-progress admission from recreating an overflowed queue.
overflow(Ref, Notify, Control) ->
    case atomics:compare_exchange(Control, 1, 0, 1) of
        ok ->
            ets:delete(?QUEUES, Ref),
            wake(Notify, Control);
        _ ->
            ok
    end.

wake(Notify, Control) ->
    case atomics:compare_exchange(Control, 2, 0, 1) of
        ok ->
            try
                Notify()
            catch
                _:_ -> ok
            end;
        _ ->
            ok
    end.

replace_queue(Ref, Previous, Next) ->
    ets:select_replace(?QUEUES, [
        {{Ref, '$1'}, [{'=:=', '$1', {const, Previous}}], [{const, {Ref, Next}}]}
    ]) == 1.

drain({Ref, _Watcher}) ->
    case ets:lookup(?TABLE, Ref) of
        [{Ref, {_Owner, Notify, Control, _Filter}}] -> drain(Ref, Notify, Control, ?CAS_ATTEMPTS);
        [] -> {batch, [], false}
    end.

drain(Ref, Notify, Control, Attempts) ->
    case atomics:get(Control, 1) of
        1 ->
            ets:delete(?QUEUES, Ref),
            overflow;
        0 when Attempts == 0 ->
            overflow(Ref, Notify, Control),
            overflow;
        0 ->
            case ets:lookup(?QUEUES, Ref) of
                [] ->
                    {batch, [], false};
                [{Ref, {Queue, _Count, _Bytes, Invalidated} = Previous}] ->
                    case replace_queue(Ref, Previous, {queue:new(), 0, 0, false}) of
                        false ->
                            drain(Ref, Notify, Control, Attempts - 1);
                        true ->
                            case atomics:get(Control, 1) of
                                1 ->
                                    ets:delete(?QUEUES, Ref),
                                    overflow;
                                0 ->
                                    {batch, queue:to_list(Queue), Invalidated}
                            end
                    end
            end
    end.

%% A periodic flush can overtake the wake already in the stream mailbox.
%% Only consuming that wake permits rearming; otherwise its gate stays set.
rearm({Ref, _Watcher}, WakeConsumed) ->
    case ets:lookup(?TABLE, Ref) of
        [{Ref, {_Owner, Notify, Control, _Filter}}] ->
            case WakeConsumed of
                true -> atomics:put(Control, 2, 0);
                false -> ok
            end,
            case {atomics:get(Control, 1), ets:lookup(?QUEUES, Ref)} of
                {1, _} ->
                    wake(Notify, Control);
                {0, [{Ref, {_Queue, Count, _Bytes, _Invalidated}}]} when Count > 0 ->
                    wake(Notify, Control);
                _ ->
                    ok
            end;
        [] ->
            ok
    end,
    nil.

%% Whether each session is running a turn, as its actor last announced. The
%% registry reads this instead of asking a session, which may be busy.
mark_running(Session, true) ->
    albedo_registry:register(albedo_running, Session, self());
mark_running(Session, false) ->
    forget(Session, self()).

running(Session) ->
    case albedo_registry:lookup(albedo_running, Session) of
        {ok, Owner} -> erlang:is_process_alive(Owner);
        _ -> false
    end.

%% Delayed cleanup from a former owner must preserve its replacement.
forget(Session, Owner) ->
    try
        ets:delete_object(albedo_running, {Session, Owner})
    catch
        error:badarg -> ok
    end,
    nil.

%% Model progress is published by the same session owner as all other live
%% observations; a bus publisher cannot capture another actor's status/tail.
register_progress(Session, Owner, Publish) ->
    albedo_registry:register(albedo_session_progress, Session, {Owner, Publish}),
    spawn(fun() ->
        Monitor = erlang:monitor(process, Owner),
        receive
            {'DOWN', Monitor, process, Owner, _} ->
                forget(Session, Owner),
                try
                    ets:delete_object(albedo_session_progress, {Session, {Owner, Publish}})
                catch
                    error:badarg -> ok
                end
        end
    end),
    nil.

progress(Session, Text) ->
    case albedo_registry:lookup(albedo_session_progress, Session) of
        {ok, {Owner, Publish}} ->
            case erlang:is_process_alive(Owner) of
                true -> Publish(Text);
                false -> nil
            end;
        _ ->
            nil
    end.
