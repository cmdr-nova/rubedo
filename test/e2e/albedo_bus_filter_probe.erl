%% Which events a fresh subscriber is admitted after an invalidation names a session.
-module(albedo_bus_filter_probe).
-export([invalidated_session_events/0]).

invalidated_session_events() ->
    Subscription = albedo_bus:subscribe_filtered(self(), fun() -> ok end, []),
    albedo_bus:publish_invalidate(<<"invalidate child">>, [<<"child">>]),
    albedo_bus:publish_activity(<<"child">>, <<"child activity">>),
    albedo_bus:publish_activity(<<"stranger">>, <<"stranger activity">>),
    albedo_bus:publish_mail({some, <<"stranger">>}, <<"child">>, <<"mail to child">>),
    albedo_bus:publish_mail({some, <<"stranger">>}, <<"other">>, <<"mail elsewhere">>),
    {batch, Events, Invalidated} = albedo_bus:drain(Subscription),
    albedo_bus:unsubscribe(Subscription),
    json:encode(#{events => Events, invalidated => Invalidated}).
