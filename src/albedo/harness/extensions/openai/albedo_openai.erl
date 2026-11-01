-module(albedo_openai).
%% Generic OpenAI-compatible provider: API-key accounts, and the model ids a
%% configured endpoint serves at its own /models route, which the host caches
%% (albedo_model_lists).

-export([listing/2, models/2, access/3, limited/5, label/4]).

%% OpenRouter's list is large and can take a while; the host waits on a first
%% fetch for only a few seconds and lets it finish behind the caller.
-define(FETCH_TIMEOUT_MS, 45000).
-define(CONNECT_TIMEOUT_MS, 5000).

%% The host cache key for an endpoint's list: the endpoint and the key it is
%% asked with. An endpoint models.dev already describes keeps its curated list.
listing(Home, Endpoint0) ->
    Endpoint = trimmed(Endpoint0),
    case curated(Endpoint) of
        true -> {error, nil};
        false -> {ok, <<Endpoint/binary, 0, (key(Home, Endpoint))/binary>>}
    end.

%% The ids ${Endpoint}/models lists, sent with the key of the saved openai
%% profile at that endpoint (none when no profile has one).
models(Home, Endpoint0) ->
    Endpoint = trimmed(Endpoint0),
    fetch(Endpoint, key(Home, Endpoint)).

trimmed(Endpoint) ->
    string:trim(unicode:characters_to_binary(Endpoint), trailing, "/").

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
