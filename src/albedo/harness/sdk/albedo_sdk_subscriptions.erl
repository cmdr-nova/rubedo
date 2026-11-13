%% Registry owns the shared table; each notifier owns its registration and
%% monitors the subscribing process. The daemon observation bus is independent.
-module(albedo_sdk_subscriptions).
-export([subscribe/2, wait/2, close/1, publish/2]).
-define(TABLE, albedo_sdk_subscriptions).

subscribe(Namespace, Key) ->
    Owner = self(),
    Ref = make_ref(),
    Id = {Namespace, Key, Ref},
    {Notifier, Monitor} = spawn_monitor(fun() ->
        OwnerMonitor = monitor(process, Owner),
        albedo_registry:register(?TABLE, Id, self()),
        Owner ! {Ref, ready},
        try
            notify(Owner, OwnerMonitor, Ref)
        after
            albedo_registry:forget(?TABLE, Id)
        end
    end),
    receive
        {Ref, ready} -> {Owner, Notifier, Monitor, Ref, Id};
        {'DOWN', Monitor, process, Notifier, Reason} -> error({subscription_failed, Reason})
    end.

notify(Owner, OwnerMonitor, Ref) ->
    receive
        wake ->
            Owner ! {?MODULE, Ref},
            receive
                close -> ok;
                {'DOWN', OwnerMonitor, process, Owner, _} -> ok
            end;
        close ->
            ok;
        {'DOWN', OwnerMonitor, process, Owner, _} ->
            ok
    end.

wait({Owner, _, _, Ref, _} = Subscription, Timeout) when
    Owner =:= self(), is_integer(Timeout), Timeout >= 0
->
    receive
        {?MODULE, Ref} -> ok
    after Timeout -> ok
    end,
    close(Subscription).

close({Owner, Notifier, Monitor, Ref, Id}) when Owner =:= self() ->
    albedo_registry:forget(?TABLE, Id),
    %% A fresh monitor also makes repeated close calls terminate immediately.
    Closing = monitor(process, Notifier),
    Notifier ! close,
    receive
        {'DOWN', Closing, process, Notifier, _} -> ok
    end,
    demonitor(Monitor, [flush]),
    %% Only Notifier sends wakes. Its exit is ordered after its last wake,
    %% so even a publisher racing the timeout cannot leave a stale message.
    receive
        {?MODULE, Ref} -> ok
    after 0 -> ok
    end,
    nil.

publish(Namespace, Key) ->
    Entries =
        try
            ets:match_object(?TABLE, {{Namespace, Key, '_'}, '_'})
        catch
            error:badarg -> []
        end,
    lists:foreach(
        fun({Id, _}) ->
            %% Taking admits at most one wake even with concurrent publishers.
            case ets:take(?TABLE, Id) of
                [{_, Notifier}] -> Notifier ! wake;
                [] -> ok
            end
        end,
        Entries
    ),
    nil.
