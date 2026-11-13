%% Owner death and timeout/wake ordering cannot be forced reliably over HTTP.
%% These tests synchronize notifier processes rather than relying on sleeps.
-module(albedo_sdk_subscriptions_test).
-include_lib("eunit/include/eunit.hrl").

owner_death_test() ->
    Parent = self(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        Subscription = albedo_sdk_subscriptions:subscribe(<<"artifacts-test">>, <<"death">>),
        Parent ! {subscription, Subscription},
        receive
            stop -> ok
        end
    end),
    receive
        {subscription, {Owner, Notifier, _, _, Id}} ->
            NotifierMonitor = monitor(process, Notifier),
            exit(Owner, kill),
            receive
                {'DOWN', OwnerMonitor, process, Owner, killed} -> ok
            after 1000 -> error(owner_alive)
            end,
            receive
                {'DOWN', NotifierMonitor, process, Notifier, normal} -> ok
            after 1000 -> error(notifier_alive)
            end,
            ?assertEqual(undefined, albedo_registry:lookup(albedo_sdk_subscriptions, Id))
    after 1000 -> error(not_registered)
    end.

multiple_waiters_and_namespace_test() ->
    First = albedo_sdk_subscriptions:subscribe(<<"artifacts-test">>, <<"shared">>),
    Second = albedo_sdk_subscriptions:subscribe(<<"artifacts-test">>, <<"shared">>),
    Other = albedo_sdk_subscriptions:subscribe(<<"other-test">>, <<"shared">>),
    try
        nil = albedo_sdk_subscriptions:publish(<<"artifacts-test">>, <<"shared">>),
        [
            begin
                {_, _, _, Ref, Id} = Subscription,
                receive
                    {albedo_sdk_subscriptions, Ref} -> ok
                after 1000 -> error(missed_wake)
                end,
                ?assertEqual(undefined, albedo_registry:lookup(albedo_sdk_subscriptions, Id))
            end
         || Subscription <- [First, Second]
        ],
        {_, _, _, OtherRef, OtherId} = Other,
        ?assertMatch({ok, _}, albedo_registry:lookup(albedo_sdk_subscriptions, OtherId)),
        receive
            {albedo_sdk_subscriptions, OtherRef} -> error(namespace_leak)
        after 0 -> ok
        end
    after
        [albedo_sdk_subscriptions:close(Subscription) || Subscription <- [First, Second, Other]]
    end.

timeout_with_queued_wake_test() -> timeout_race(wake_first).
timeout_before_late_publish_test() -> timeout_race(close_first).

timeout_race(Order) ->
    Subscription =
        {_, Notifier, _, Ref, Id} =
        albedo_sdk_subscriptions:subscribe(<<"artifacts-test">>, <<"race">>),
    Owner = self(),
    %% Resume only after close is sent, forcing wait's timeout branch while
    %% the notifier has a wake queued, or forcing a late publisher after close.
    {Tracer, TracerMonitor} = spawn_monitor(fun() ->
        true = erlang:suspend_process(Notifier),
        Owner ! suspended,
        receive
            {trace, Owner, send, close, Notifier} ->
                case Order of
                    close_first ->
                        albedo_sdk_subscriptions:publish(<<"artifacts-test">>, <<"race">>),
                        %% Also force the message from a publisher that took
                        %% the registry entry before close but sent afterward.
                        Notifier ! wake;
                    wake_first ->
                        ok
                end,
                erlang:resume_process(Notifier)
        after 1000 ->
            erlang:resume_process(Notifier),
            error(close_not_seen)
        end
    end),
    receive
        suspended -> ok
    after 1000 -> error(not_suspended)
    end,
    erlang:trace(Owner, true, [send, {tracer, Tracer}]),
    try
        case Order of
            wake_first -> albedo_sdk_subscriptions:publish(<<"artifacts-test">>, <<"race">>);
            close_first -> ok
        end,
        nil = albedo_sdk_subscriptions:wait(Subscription, 0),
        ?assertNot(is_process_alive(Notifier)),
        ?assertEqual(undefined, albedo_registry:lookup(albedo_sdk_subscriptions, Id)),
        receive
            {albedo_sdk_subscriptions, Ref} -> error(stale_wake)
        after 0 -> ok
        end,
        nil = albedo_sdk_subscriptions:close(Subscription),
        receive
            {'DOWN', TracerMonitor, process, Tracer, normal} -> ok
        after 1000 -> error(tracer_failed)
        end
    after
        erlang:trace(Owner, false, [send]),
        try
            erlang:resume_process(Notifier)
        catch
            error:badarg -> ok
        end,
        albedo_sdk_subscriptions:close(Subscription)
    end.
