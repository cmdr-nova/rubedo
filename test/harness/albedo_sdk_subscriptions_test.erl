%% Owner death and timeout/wake ordering cannot be forced reliably over HTTP.
%% These tests synchronize notifier processes rather than relying on sleeps.
%% A subscription is the Gleam record
%% {subscription, Owner, Notifier, Monitor, Wakes, Id}, and a wake arrives on
%% the Wakes subject as {Tag, nil}.
-module(albedo_sdk_subscriptions_test).
-include_lib("eunit/include/eunit.hrl").
-define(SUBSCRIPTIONS, 'albedo@harness@sdk@subscriptions').

owner_death_test() ->
    Parent = self(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        Subscription = ?SUBSCRIPTIONS:subscribe(<<"artifacts-test">>, <<"death">>),
        Parent ! {subscription, Subscription},
        receive
            stop -> ok
        end
    end),
    receive
        {subscription, {subscription, Owner, Notifier, _, _, Id}} ->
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
    First = ?SUBSCRIPTIONS:subscribe(<<"artifacts-test">>, <<"shared">>),
    Second = ?SUBSCRIPTIONS:subscribe(<<"artifacts-test">>, <<"shared">>),
    Other = ?SUBSCRIPTIONS:subscribe(<<"other-test">>, <<"shared">>),
    try
        nil = ?SUBSCRIPTIONS:publish(<<"artifacts-test">>, <<"shared">>),
        [
            begin
                {subscription, _, _, _, {subject, _, Ref}, Id} = Subscription,
                receive
                    {Ref, nil} -> ok
                after 1000 -> error(missed_wake)
                end,
                ?assertEqual(undefined, albedo_registry:lookup(albedo_sdk_subscriptions, Id))
            end
         || Subscription <- [First, Second]
        ],
        {subscription, _, _, _, {subject, _, OtherRef}, OtherId} = Other,
        ?assertMatch({ok, _}, albedo_registry:lookup(albedo_sdk_subscriptions, OtherId)),
        receive
            {OtherRef, nil} -> error(namespace_leak)
        after 0 -> ok
        end
    after
        [?SUBSCRIPTIONS:close(Subscription) || Subscription <- [First, Second, Other]]
    end.

timeout_with_queued_wake_test() -> timeout_race(wake_first).
timeout_before_late_publish_test() -> timeout_race(close_first).

timeout_race(Order) ->
    Subscription =
        {subscription, _, Notifier, _, {subject, _, Ref}, Id} =
        ?SUBSCRIPTIONS:subscribe(<<"artifacts-test">>, <<"race">>),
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
                        ?SUBSCRIPTIONS:publish(<<"artifacts-test">>, <<"race">>),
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
            wake_first -> ?SUBSCRIPTIONS:publish(<<"artifacts-test">>, <<"race">>);
            close_first -> ok
        end,
        nil = ?SUBSCRIPTIONS:wait(Subscription, 0),
        ?assertNot(is_process_alive(Notifier)),
        ?assertEqual(undefined, albedo_registry:lookup(albedo_sdk_subscriptions, Id)),
        receive
            {Ref, nil} -> error(stale_wake)
        after 0 -> ok
        end,
        nil = ?SUBSCRIPTIONS:close(Subscription),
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
        ?SUBSCRIPTIONS:close(Subscription)
    end.
