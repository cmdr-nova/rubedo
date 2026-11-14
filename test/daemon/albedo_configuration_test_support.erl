%% Direct HTTP settings publisher checks use a disposable home, no daemon or
%% listener. Failed validation and stale ETags cannot change its documents.
-module(albedo_configuration_test_support).
-export([http_roundtrip/0, named_profile_isolation/0]).

http_roundtrip() ->
    with_home(fun(Home) ->
        Config = #{
            <<"unrelated">> => #{<<"keep">> => true},
            <<"active">> => <<"aws">>,
            <<"providers">> => #{
                <<"aws">> => #{
                    <<"extension">> => <<"bedrock">>,
                    <<"model">> => <<"fixture">>,
                    <<"protocol">> => <<"chat_completions">>,
                    <<"custom">> => <<"keep">>
                }
            }
        },
        ok = file:write_file(filename:join(Home, <<"config.json">>), json:encode(Config)),
        {Before, Tag0} = observe(Home),
        {ok, PlainProvider} = 'albedo@harness@sdk@profiles':named(Home, <<"aws">>),
        null = maps:get(<<"api">>, profile(Before)),
        null = maps:get(<<"account_id">>, profile(Before)),
        null = maps:get(<<"account_ids">>, profile(Before)),
        {ok, ChangedJSON} = patch(Home, Tag0, #{<<"api">> => <<"converse">>}),
        Changed = json:decode(ChangedJSON),
        Resource = maps:get(<<"resource">>, Changed),
        Tag1 = maps:get(<<"etag">>, Resource),
        true = Tag1 =/= Tag0,
        <<"converse">> = maps:get(<<"api">>, profile(maps:get(<<"value">>, Resource))),
        {Observed1, Tag1} = observe(Home),
        {ok, ConverseProvider} = 'albedo@harness@sdk@profiles':named(Home, <<"aws">>),
        true = PlainProvider =/= ConverseProvider,
        <<"converse">> = maps:get(<<"api">>, profile(Observed1)),
        null = maps:get(<<"account_id">>, profile(Observed1)),
        null = maps:get(<<"account_ids">>, profile(Observed1)),
        {ok, ModelChanged} = patch(Home, Tag1, #{<<"model">> => <<"changed">>}),
        {Observed2, Tag2} = observe(Home),
        Tag2 = maps:get(<<"etag">>, maps:get(<<"resource">>, json:decode(ModelChanged))),
        <<"converse">> = maps:get(<<"api">>, profile(Observed2)),
        <<"chat_completions">> = maps:get(<<"protocol">>, profile(Observed2)),
        <<"changed">> = maps:get(<<"model">>, profile(Observed2)),
        {ok, BeforeMessagesProvider} = 'albedo@harness@sdk@profiles':named(Home, <<"aws">>),
        Stored = albedo_settings_store:read(Home, <<"config.json">>),
        #{<<"keep">> := true} = maps:get(<<"unrelated">>, Stored),
        <<"keep">> = maps:get(<<"custom">>, maps:get(<<"aws">>, maps:get(<<"providers">>, Stored))),
        Bytes = document_bytes(Home),
        {error, {412, <<"precondition_failed">>, _}} = patch(Home, Tag0, #{
            <<"api">> => <<"messages">>
        }),
        Bytes = document_bytes(Home),
        lists:foreach(
            fun(API) ->
                {error, {400, <<"invalid_request">>, _}} = patch(Home, Tag2, #{<<"api">> => API}),
                Bytes = document_bytes(Home),
                {_, Tag2} = observe(Home)
            end,
            [
                <<"">>,
                <<"unknown">>,
                <<"converse_stream">>,
                <<"Converse">>,
                <<" converse">>,
                null,
                1,
                true
            ]
        ),
        {ok, _} = patch(Home, Tag2, #{<<"api">> => <<"messages">>}),
        {Observed3, _} = observe(Home),
        <<"messages">> = maps:get(<<"api">>, profile(Observed3)),
        {ok, MessagesProvider} = 'albedo@harness@sdk@profiles':named(Home, <<"aws">>),
        true = BeforeMessagesProvider =/= MessagesProvider,
        null = maps:get(<<"account_id">>, profile(Observed3)),
        null = maps:get(<<"account_ids">>, profile(Observed3)),
        rotation_roundtrip(Home),
        nil
    end).

rotation_roundtrip(Home) ->
    Config = albedo_settings_store:read(Home, <<"config.json">>),
    Profiles = maps:get(<<"providers">>, Config),
    KeyProfile = #{
        <<"extension">> => <<"openai">>,
        <<"model">> => <<"fixture">>,
        <<"baseUrl">> => <<"http://127.0.0.1:1/v1">>,
        <<"protocol">> => <<"chat_completions">>
    },
    ok = file:write_file(
        filename:join(Home, <<"config.json">>),
        json:encode(
            Config#{<<"providers">> => Profiles#{<<"aws">> => KeyProfile}}
        )
    ),
    {_, Tag0} = observe(Home),
    {ok, _} = patch(Home, Tag0, #{<<"api_key">> => <<"fixture-key-one">>}),
    {First, Tag1} = observe(Home),
    FirstId = maps:get(<<"account_id">>, profile(First)),
    true = is_binary(FirstId),
    null = maps:get(<<"account_ids">>, profile(First)),
    {ok, _} = patch(Home, Tag1, #{<<"api_key">> => <<"fixture-key-two">>}),
    {Second, Tag2} = observe(Home),
    SecondId = maps:get(<<"account_id">>, profile(Second)),
    true = FirstId =/= SecondId,
    null = maps:get(<<"account_ids">>, profile(Second)),
    true = maps:get(<<"has_key">>, profile(Second)),
    Bytes = document_bytes(Home),
    Ids = [FirstId, SecondId],
    {error, {400, <<"credential_conflict">>, _}} = patch(Home, Tag2, #{<<"account_ids">> => Ids}),
    Bytes = document_bytes(Home),
    {ok, _} = patch(Home, Tag2, #{<<"account_id">> => null, <<"account_ids">> => Ids}),
    {Rotating, Tag3} = observe(Home),
    null = maps:get(<<"account_id">>, profile(Rotating)),
    Ids = maps:get(<<"account_ids">>, profile(Rotating)),
    {ok, _} = patch(Home, Tag3, #{<<"model">> => <<"changed">>}),
    {Unchanged, Tag4} = observe(Home),
    Ids = maps:get(<<"account_ids">>, profile(Unchanged)),
    {ok, _} = patch(Home, Tag4, #{<<"account_ids">> => null, <<"account_id">> => FirstId}),
    {Pinned, _} = observe(Home),
    FirstId = maps:get(<<"account_id">>, profile(Pinned)),
    null = maps:get(<<"account_ids">>, profile(Pinned)),
    Stored = albedo_settings_store:read(Home, <<"config.json">>),
    false = maps:is_key(<<"apiKey">>, maps:get(<<"aws">>, maps:get(<<"providers">>, Stored))),
    false = maps:is_key(
        <<"aws">>, maps:get(<<"providers">>, albedo_settings_store:read(Home, <<"creds.json">>))
    ),
    ok.

named_profile_isolation() ->
    with_home(fun(Home) ->
        Good = #{
            <<"extension">> => <<"bedrock">>,
            <<"model">> => <<"fixture">>,
            <<"protocol">> => <<"chat_completions">>,
            <<"api">> => <<"converse">>
        },
        Bad = Good#{<<"api">> => <<"unknown">>},
        ok = file:write_file(
            filename:join(Home, <<"config.json">>),
            json:encode(
                #{
                    <<"active">> => <<"good">>,
                    <<"providers">> => #{<<"good">> => Good, <<"bad">> => Bad}
                }
            )
        ),
        {ok, _} = 'albedo@harness@sdk@profiles':active(Home),
        {ok, _} = 'albedo@harness@sdk@profiles':named(Home, <<"good">>),
        {error, _} = 'albedo@harness@sdk@profiles':named(Home, <<"bad">>),
        {ok, [_, _]} = 'albedo@harness@sdk@profiles':profiles(Home),
        nil
    end).

profile(Group) -> maps:get(<<"aws">>, maps:get(<<"profiles">>, Group)).

observe(Home) ->
    {ok, {group_snapshot, JSON, {some, Tag}}} = albedo_settings_http:observe(
        Home, <<"providers">>, []
    ),
    {json:decode(JSON), Tag}.

patch(Home, Tag, Change) ->
    JSON = iolist_to_binary(json:encode(#{<<"profiles">> => #{<<"aws">> => Change}})),
    albedo_settings_http:patch(
        Home,
        <<"providers">>,
        Tag,
        JSON,
        [<<"bedrock">>, <<"openai">>],
        [],
        fun(_) -> error(unused_resolver) end,
        fun(_, _) -> error(unused_defaults) end,
        [],
        none,
        'albedo@harness@sdk@key_environment':empty()
    ).

document_bytes(Home) ->
    [
        file:read_file(filename:join(Home, Name))
     || Name <-
            [<<"config.json">>, <<"creds.json">>, <<"settings-revisions.json">>]
    ].

with_home(Run) ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Home = unicode:characters_to_binary(
        filename:join(
            Root,
            "albedo-configuration-" ++ integer_to_list(erlang:unique_integer([positive]))
        )
    ),
    ok = file:make_dir(Home),
    try
        Run(Home)
    after
        ok = file:del_dir_r(Home)
    end.
