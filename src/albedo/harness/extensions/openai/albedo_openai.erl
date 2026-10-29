-module(albedo_openai).
%% Generic OpenAI-compatible provider: the model ids a configured endpoint
%% serves, asked from its own /models route and remembered for a while, so an
%% endpoint that never answers costs one timeout per window, not one per
%% caller (the model picker and every agent spawn list every profile).

-export([models/2, access/3, limited/5, label/4]).

-define(FETCH_TIMEOUT_MS, 5000).
-define(CONNECT_TIMEOUT_MS, 2000).
-define(LISTED_TTL_MS, 300000).
-define(FAILED_TTL_MS, 60000).

%% The ids ${Endpoint}/models lists, sent with the key of the saved openai
%% profile at that endpoint (none when no profile has one). The endpoints
%% models.dev already describes keep its curated list.
models(Home0, Endpoint0) ->
    Endpoint = string:trim(unicode:characters_to_binary(Endpoint0), trailing, "/"),
    case curated(Endpoint) of
        true -> {error, <<"models.dev lists this endpoint">>};
        false -> remembered(Endpoint, key(Home0, Endpoint))
    end.

%% A changed key (a new login) is a different entry, so it is asked at once.
%% One fetcher asks per entry: callers that arrive while it waits share its wait
%% and its answer, a failure included, instead of each opening a connection.
remembered(Endpoint, Key) ->
    Entry = {Endpoint, erlang:phash2(Key)},
    case fresh(Entry) of
        {ok, Result} -> Result;
        none ->
            Fetcher = fetcher(Entry, Endpoint, Key),
            Monitor = monitor(process, Fetcher),
            receive {'DOWN', Monitor, process, Fetcher, _} -> ok
            after ?FETCH_TIMEOUT_MS + ?CONNECT_TIMEOUT_MS + 1000 ->
                demonitor(Monitor, [flush])
            end,
            case fresh(Entry) of
                {ok, Result} -> Result;
                none -> {error, <<"could not reach endpoint: timeout">>}
            end
    end.

fresh(Entry) ->
    Now = erlang:monotonic_time(millisecond),
    case albedo_registry:lookup(albedo_openai_models, Entry) of
        {ok, {Until, Result}} when Until > Now -> {ok, Result};
        _ -> none
    end.

%% The process asking this entry's endpoint: the one already asking, or a new one
%% that records its answer, clears the claim and exits.
fetcher(Entry, Endpoint, Key) ->
    Claim = {asking, Entry},
    albedo_registry:register(albedo_openai_models, table_ready, true),
    case ets:lookup(albedo_openai_models, Claim) of
        [{_, Asking}] ->
            case is_process_alive(Asking) of
                true -> Asking;
                false ->
                    ets:delete_object(albedo_openai_models, {Claim, Asking}),
                    fetcher(Entry, Endpoint, Key)
            end;
        [] -> start_fetcher(Claim, Entry, Endpoint, Key)
    end.

start_fetcher(Claim, Entry, Endpoint, Key) ->
    Parent = self(),
    Fetcher = spawn(fun() ->
        receive {Parent, go} -> ok end,
        try
            Result = fetch(Endpoint, Key),
            Ttl = case Result of {ok, _} -> ?LISTED_TTL_MS; _ -> ?FAILED_TTL_MS end,
            Fetched = erlang:monotonic_time(millisecond),
            albedo_registry:register(albedo_openai_models, Entry, {Fetched + Ttl, Result}),
            ets:select_delete(albedo_openai_models,
                [{{'_', {'$1', '_'}}, [{'=<', '$1', Fetched}], [true]}])
        after
            ets:delete(albedo_openai_models, Claim)
        end
    end),
    case ets:insert_new(albedo_openai_models, {Claim, Fetcher}) of
        true -> Fetcher ! {Parent, go}, Fetcher;
        false ->
            exit(Fetcher, kill),
            fetcher(Entry, Endpoint, Key)
    end.

curated(Endpoint) ->
    case uri_string:parse(Endpoint) of
        #{host := Host} ->
            Host =:= <<"api.openai.com">> orelse Host =:= <<"chatgpt.com">>;
        _ -> false
    end.

fetch(<<>>, _Key) ->
    {error, <<"no endpoint">>};
fetch(Endpoint, Key) ->
    Auth = case Key of
        <<>> -> [];
        _ -> [{"authorization", ["Bearer ", Key]}]
    end,
    Headers = Auth ++ [{"accept", "application/json"}, {"user-agent", "albedo"}],
    case albedo_http:get(<<Endpoint/binary, "/models">>, Headers,
                         ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} -> ids(Body);
        {ok, {Status, _, _}} ->
            {error, iolist_to_binary(io_lib:format("endpoint returned HTTP ~B", [Status]))};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("could not reach endpoint: ~p", [Reason]))}
    end.

ids(Body) ->
    try json:decode(iolist_to_binary(Body)) of
        #{<<"data">> := List} when is_list(List) ->
            {ok, lists:usort([Id || #{<<"id">> := Id} <- List, is_binary(Id), is_chat_model(Id)])};
        _ -> {error, <<"unexpected /models response shape">>}
    catch _:_ -> {error, <<"invalid JSON from /models">>}
    end.

key(Home, Endpoint) ->
    ConfigKeys = case albedo_credentials:config(unicode:characters_to_list(Home)) of
        {ok, #{<<"providers">> := Providers}} when is_map(Providers) ->
            [Key || {_, #{<<"apiKey">> := <<_, _/binary>> = Key} = Profile}
                <- lists:sort(maps:to_list(Providers)),
                maps:get(<<"extension">>, Profile, <<"openai">>) =:= <<"openai">>,
                string:trim(maps:get(<<"baseUrl">>, Profile, <<>>), trailing, "/") =:= Endpoint];
        _ -> []
    end,
    AccountKeys = case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} -> [Key || #{<<"apiKey">> := <<_, _/binary>> = Key,
            <<"endpoint">> := AccountEndpoint} <- albedo_credentials:values(Data, <<"openai">>),
            string:trim(AccountEndpoint, trailing, "/") =:= Endpoint];
        _ -> []
    end,
    EnvKeys = [maps:get(<<"apiKey">>, V) || V <- albedo_key_accounts:env(Home, <<"openai">>, Endpoint)],
    hd(ConfigKeys ++ AccountKeys ++ EnvKeys ++ [<<>>]).

%% Keep non-chat entitlements out of every compatible endpoint's picker.
is_chat_model(<<"auto">>) -> false;
is_chat_model(Id) ->
    binary:match(string:lowercase(Id), [<<"audio">>, <<"tts">>, <<"realtime">>,
        <<"image">>, <<"wan">>, <<"asr">>, <<"livetranslate">>]) =:= nomatch.

access(Home, Profile, Session) ->
    case albedo_key_accounts:resolve(Home, <<"openai">>, Profile) of
        {ok, []} -> {error, <<"No API key for this profile; add a key in /login">>};
        {ok, Values} ->
            [First | _] = albedo_accounts:order(<<"openai">>, Values, Session, fun albedo_key_accounts:identity/1),
            albedo_accounts:remember(<<"openai">>, Session, albedo_key_accounts:identity(First)),
            Endpoint = maps:get(<<"endpoint">>, First), Key = maps:get(<<"apiKey">>, First),
            case Endpoint =/= <<>> andalso binary:match(Key, [<<"\r">>, <<"\n">>]) =:= nomatch of
                true -> {ok, {Endpoint, Key}};
                false -> {error, <<"OpenAI provider configuration is invalid; run /login">>}
            end;
        Error -> Error
    end.

limited(Home, Profile, Endpoint, Key, Lasting) ->
    case matching(Home, Profile, Endpoint, Key) of
        [Account | _] -> albedo_key_accounts:limited(Home, <<"openai">>, Profile, Account, Lasting);
        [] -> {error, <<"The key account is no longer available">>}
    end.

label(Home, Profile, Endpoint, Key) ->
    case matching(Home, Profile, Endpoint, Key) of
        [Account | _] -> maps:get(<<"label">>, Account, albedo_key_accounts:label(Key));
        [] -> albedo_key_accounts:label(Key)
    end.

matching(Home, Profile, Endpoint, Key) ->
    case albedo_key_accounts:resolve(Home, <<"openai">>, Profile) of
        {ok, Values} -> [V || V <- Values, maps:get(<<"endpoint">>, V) =:= Endpoint,
            maps:get(<<"apiKey">>, V) =:= Key];
        _ -> []
    end.
