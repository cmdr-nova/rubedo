%% Which events a fresh subscriber is admitted after an invalidation names a session.
-module(albedo_bus_filter_probe).
-export([invalidated_session_events/0, stale_refresh/0, moving_membership/0]).

invalidated_session_events() ->
    Subscription = 'albedo@daemon@bus_queues':subscribe_filtered(self(), fun() -> ok end, []),
    'albedo@daemon@bus_queues':publish_invalidate(<<"invalidate child">>, [<<"child">>]),
    'albedo@daemon@bus_queues':publish_activity(<<"child">>, <<"child activity">>),
    'albedo@daemon@bus_queues':publish_activity(<<"stranger">>, <<"stranger activity">>),
    'albedo@daemon@bus_queues':publish_mail(
        {some, <<"stranger">>}, <<"child">>, <<"mail to child">>
    ),
    'albedo@daemon@bus_queues':publish_mail(
        {some, <<"stranger">>}, <<"other">>, <<"mail elsewhere">>
    ),
    {batch, Events, Invalidated} = 'albedo@daemon@bus':drain(Subscription),
    'albedo@daemon@bus_queues':unsubscribe(Subscription),
    json:encode(#{events => Events, invalidated => Invalidated}).

%% This is the refresh's exact ordering, with publication between its read
%% revision and its attempted replacement. No scheduler timing is needed.
stale_refresh() ->
    Subscription = 'albedo@daemon@bus_queues':subscribe_filtered(self(), fun() -> ok end, [
        <<"old">>
    ]),
    try
        Revision = 'albedo@daemon@bus_queues':filter_revision(Subscription),
        'albedo@daemon@bus_queues':publish_invalidate(<<"invalidate child">>, [<<"child">>]),
        'albedo@daemon@bus_queues':set_filter(Subscription, Revision, [<<"old">>]),
        'albedo@daemon@bus_queues':publish_activity(<<"child">>, <<"child activity">>),
        'albedo@daemon@bus_queues':publish_mail(none, <<"child">>, <<"child mail">>),
        'albedo@daemon@bus_queues':publish_activity(<<"stranger">>, <<"unrelated">>),
        {batch, Before, true} = 'albedo@daemon@bus':drain(Subscription),
        GlobalRevision = 'albedo@daemon@bus_queues':filter_revision(Subscription),
        'albedo@daemon@bus_queues':publish_invalidate(<<"global invalidate">>, []),
        'albedo@daemon@bus_queues':set_filter(Subscription, GlobalRevision, []),
        'albedo@daemon@bus_queues':publish_activity(<<"child">>, <<"after global invalidate">>),
        {batch, Global, true} = 'albedo@daemon@bus':drain(Subscription),
        Fresh = 'albedo@daemon@bus_queues':filter_revision(Subscription),
        'albedo@daemon@bus_queues':set_filter(Subscription, Fresh, []),
        'albedo@daemon@bus_queues':publish_activity(<<"child">>, <<"removed activity">>),
        'albedo@daemon@bus_queues':publish_mail(none, <<"child">>, <<"removed mail">>),
        {batch, After, false} = 'albedo@daemon@bus':drain(Subscription),
        'albedo@daemon@bus_queues':unsubscribe(Subscription),
        'albedo@daemon@bus_queues':set_filter(Subscription, Fresh, [<<"child">>]),
        {batch, Closed, false} = 'albedo@daemon@bus':drain(Subscription),
        json:encode(#{before => Before, global => Global, after_refresh => After, closed => Closed})
    after
        'albedo@daemon@bus_queues':unsubscribe(Subscription)
    end.

%% Move an unseen member above the first page's cursor on the real store.
%% Separate ranked snapshots omit it; whole-query membership must retain it.
moving_membership() ->
    [Name] = [
        Candidate
     || Candidate <- registered(),
        lists:prefix("albedo_registry", atom_to_list(Candidate))
    ],
    Registry = 'gleam@erlang@process':named_subject(Name),
    {ok, Runtime} = 'albedo@daemon@registry':host(Registry),
    Ledger = 'albedo@harness@runtime':ledger(Runtime),
    {ok, nil} = 'albedo@harness@sdk@store':query(Ledger, fun(Db) ->
        'albedo@harness@sdk@store':exec(Db, <<
            "WITH RECURSIVE numbers(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<205) "
            "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at) "
            "SELECT printf('membership-%03d',n),'/membership','test','chat',1,1000-n FROM numbers"
        >>)
    end),
    try
        Filter =
            {filter, false, none, none, {some, <<"/membership">>}, none, none, none, false, none,
                []},
        {ok, {page, _, {some, Cursor}, _}} = 'albedo@daemon@session_collection':page(
            Ledger, Filter, none, 200
        ),
        {ok, nil} = 'albedo@harness@sdk@store':query(Ledger, fun(Db) ->
            'albedo@harness@sdk@store':exec(
                Db, <<"UPDATE sessions SET activity_at=2000,opens=1 WHERE id='membership-205'">>
            )
        end),
        {ok, {page, Tail, _, _}} = 'albedo@daemon@session_collection':page(
            Ledger, Filter, {some, Cursor}, 200
        ),
        {ok, Members} = 'albedo@daemon@session_collection':ids(Ledger, Filter),
        Frequent = setelement(9, Filter, true),
        {ok, FrequentMembers} = 'albedo@daemon@session_collection':ids(Ledger, Frequent),
        json:encode(#{
            tail_count => length(Tail),
            count => length(Members),
            moved_present => lists:member(<<"membership-205">>, Members),
            frequent_count => length(FrequentMembers)
        })
    after
        {ok, nil} = 'albedo@harness@sdk@store':query(Ledger, fun(Db) ->
            'albedo@harness@sdk@store':exec(Db, <<"DELETE FROM sessions WHERE cwd='/membership'">>)
        end)
    end.
