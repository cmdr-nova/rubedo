-module(albedo_perplexity).
%% Perplexity provider: the API key its Agent API and Search API share, the
%% profile's endpoint, and the model ids the Agent API lists.
%%
%% A key is a key account in creds.json's `accounts.perplexity` (what /login
%% and PUT /auth/keys save, one object or an array), a profile's own `apiKey`
%% until startup migrates it, or PERPLEXITY_API_KEY in the daemon's
%% environment. The Search API belongs to no profile, so `key/1` answers with
%% the first key albedo can see: the active profile's, then any saved one,
%% then the environment's.

-export([access/3, key/1, label/3, limited/4, models/2, default_base_url/0]).

-define(STORE, <<"perplexity">>).
-define(DEFAULT_BASE_URL, <<"https://api.perplexity.ai/v1">>).
-define(FETCH_TIMEOUT_MS, 10000).
-define(CONNECT_TIMEOUT_MS, 5000).
-define(LISTED_TTL_MS, 300000). %% five minutes
-define(FAILED_TTL_MS, 60000).
-define(CACHE, {?MODULE, models}).

%% The Agent API root a profile uses when it names none.
default_base_url() ->
    ?DEFAULT_BASE_URL.

%% ---- credentials --------------------------------------------------------

%% The session's endpoint and key. A profile pins one account, rotates through
%% an explicit list, or uses one plain credential; sibling profiles never join.
access(Home0, Profile0, Session0) ->
    Home = text(Home0),
    Profile = binary(Profile0),
    Session = binary(Session0),
    case albedo_key_accounts:resolve(Home, ?STORE, Profile) of
        {ok, Values} when is_list(Values), Values =/= [] ->
            [First | _] = albedo_accounts:order(?STORE, Values, Session,
                fun albedo_key_accounts:identity/1),
            case maps:get(<<"apiKey">>, First, <<>>) of
                <<>> ->
                    {error, <<"Perplexity is not authenticated; run /login and add a Perplexity API key">>};
                Key ->
                    albedo_accounts:remember(?STORE, Session,
                        albedo_key_accounts:identity(First)),
                    {ok, {endpoint(Home, Profile, First), Key}}
            end;
        {ok, []} ->
            %% A profile that names no endpoint cannot reach the catalog's
            %% environment names, so the variable is read directly here.
            case env_key() of
                <<>> ->
                    {error, <<"Perplexity is not authenticated; run /login and add a Perplexity API key">>};
                Key ->
                    {ok, {endpoint(Home, Profile, #{}), Key}}
            end;
        Error ->
            Error
    end.

%% The first key albedo can see, for the Search API, which has no profile.
key(Home0) ->
    case keys(text(Home0)) of
        [Key | _] -> {ok, Key};
        [] ->
            {error, <<"Perplexity needs an API key: add one in /login, or set PERPLEXITY_API_KEY">>}
    end.

keys(Home) ->
    unique(profile_keys(Home) ++ saved_keys(Home) ++ [env_key()]).

%% A profile's own key, the active profile first.
profile_keys(Home) ->
    Active = case albedo_credentials:config(Home) of
        {ok, #{<<"active">> := Name}} when is_binary(Name) -> Name;
        _ -> <<>>
    end,
    Profiles = case albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := Providers}} when is_map(Providers) ->
            [Name || {Name, Profile} <- lists:sort(maps:to_list(Providers)),
                     is_map(Profile),
                     maps:get(<<"extension">>, Profile, <<"openai">>) =:= ?STORE];
        _ ->
            []
    end,
    Ordered = case lists:member(Active, Profiles) of
        true -> [Active | lists:delete(Active, Profiles)];
        false -> Profiles
    end,
    [Key || Name <- Ordered,
            <<_, _/binary>> = Key <- [profile_key(Home, Name)]].

profile_key(Home, Profile) ->
    maps:get(<<"apiKey">>, profile_settings(Home, Profile), <<>>).

%% Every saved key account, in stored order.
saved_keys(Home) ->
    case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} ->
            [Key || #{<<"type">> := <<"key">>} = Value <- albedo_credentials:values(Data, ?STORE),
                    <<_, _/binary>> = Key <- [maps:get(<<"apiKey">>, Value, <<>>)]];
        _ ->
            []
    end.

env_key() ->
    env("PERPLEXITY_API_KEY").

env(Name) ->
    case os:getenv(Name) of
        Value when is_list(Value), Value =/= "" ->
            unicode:characters_to_binary(string:trim(Value));
        _ ->
            <<>>
    end.

%% The endpoint a credential speaks to: the account's own, then the
%% profile's, then the environment's, then the Agent API.
endpoint(_Home, _Profile, #{<<"endpoint">> := <<_, _/binary>> = Endpoint}) ->
    resolve_base_url(Endpoint);
endpoint(Home, Profile, _Account) ->
    resolve_base_url(first_nonempty([
        maps:get(<<"baseUrl">>, profile_settings(Home, Profile), <<>>),
        env("PERPLEXITY_BASE_URL")
    ])).

resolve_base_url(<<>>) ->
    ?DEFAULT_BASE_URL;
resolve_base_url(Url) when is_binary(Url) ->
    case string:trim(Url, trailing, "/") of
        <<>> -> ?DEFAULT_BASE_URL;
        Trimmed -> Trimmed
    end;
resolve_base_url(Url) when is_list(Url) ->
    resolve_base_url(unicode:characters_to_binary(Url));
resolve_base_url(_) ->
    ?DEFAULT_BASE_URL.

profile_settings(Home, Profile) ->
    case albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := #{Profile := Saved}}} when is_map(Saved) -> Saved;
        _ -> #{}
    end.

first_nonempty([]) -> <<>>;
first_nonempty([<<_, _/binary>> = Value | _]) -> Value;
first_nonempty([_ | Rest]) -> first_nonempty(Rest).

unique(Values) ->
    lists:reverse(lists:foldl(fun
        (<<>>, Acc) -> Acc;
        (Value, Acc) ->
            case lists:member(Value, Acc) of
                true -> Acc;
                false -> [Value | Acc]
            end
    end, [], Values)).

%% ---- limits -------------------------------------------------------------

%% Records the limit a 429 reports against the key that met it, and names the
%% credential the next turn would use.
limited(Home0, Profile0, Key0, Lasting) ->
    Home = text(Home0),
    Profile = binary(Profile0),
    Key = binary(Key0),
    case matching(Home, Profile, Key) of
        [Account | _] ->
            albedo_key_accounts:limited(Home, ?STORE, Profile, Account, Lasting);
        [] ->
            {error, <<"The key account is no longer available">>}
    end.

%% The label of the account that served, without ever naming the key.
label(Home0, Profile0, Key0) ->
    Home = text(Home0),
    Profile = binary(Profile0),
    Key = binary(Key0),
    case matching(Home, Profile, Key) of
        [Account | _] ->
            maps:get(<<"label">>, Account, albedo_key_accounts:label(Key));
        [] ->
            albedo_key_accounts:label(Key)
    end.

matching(Home, Profile, Key) ->
    case albedo_key_accounts:resolve(Home, ?STORE, Profile) of
        {ok, Values} ->
            [Value || Value <- Values, maps:get(<<"apiKey">>, Value, <<>>) =:= Key];
        _ -> []
    end.

%% ---- models catalog -----------------------------------------------------

%% The model ids the Agent API lists. A fresh answer is remembered for every
%% endpoint it was asked at, so a picker that lists every profile asks an
%% endpoint once per window rather than once per row, and a changed key is asked
%% at once. The whole cache is one term: a rotated key or an endpoint dropped
%% from a profile cannot leave an id list behind in the node's storage.
models(Home0, Endpoint0) ->
    Endpoint = resolve_base_url(Endpoint0),
    case key(text(Home0)) of
        {ok, Key} -> remembered(Endpoint, Key);
        {error, _} = Error -> Error
    end.

remembered(Endpoint, Key) ->
    Now = erlang:monotonic_time(millisecond),
    Cache = cached(),
    Fingerprint = erlang:phash2(Key),
    case maps:get(Endpoint, Cache, none) of
        {Until, Fingerprint, Result} when Until > Now ->
            Result;
        _ ->
            Result = fetch(Endpoint, Key),
            Ttl = case Result of
                {ok, _} -> ?LISTED_TTL_MS;
                _ -> ?FAILED_TTL_MS
            end,
            %% Entries no endpoint has touched for a window are gone, so the map
            %% is bounded by the endpoints in use, not by every endpoint ever.
            Kept = maps:filter(fun(_, {Until, _, _}) -> Until > Now end, Cache),
            persistent_term:put(?CACHE, Kept#{Endpoint => {Now + Ttl, Fingerprint, Result}}),
            Result
    end.

cached() ->
    try persistent_term:get(?CACHE) of
        Cache when is_map(Cache) -> Cache;
        _ -> #{}
    catch
        error:badarg -> #{}
    end.

fetch(Endpoint, Key) ->
    Headers = [
        {"authorization", ["Bearer ", Key]},
        {"accept", "application/json"},
        {"user-agent", "albedo"}
    ],
    Url = binary_to_list(Endpoint) ++ "/models",
    case albedo_http:get(Url, Headers, ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} ->
            ids(Body);
        {ok, {401, _, _}} ->
            {error, <<"Perplexity refused the API key">>};
        {ok, {Status, _, _}} ->
            {error, iolist_to_binary(io_lib:format("endpoint returned HTTP ~B", [Status]))};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("could not reach endpoint: ~p", [Reason]))}
    end.

ids(Body) ->
    try json:decode(iolist_to_binary(Body)) of
        #{<<"data">> := List} when is_list(List) ->
            Names = [Id || #{<<"id">> := Id} <- List, is_binary(Id), Id =/= <<>>],
            case Names of
                [] -> {error, <<"endpoint listed no models">>};
                _ -> {ok, lists:usort(Names)}
            end;
        _ ->
            {error, <<"unexpected /models response shape">>}
    catch
        _:_ -> {error, <<"invalid JSON from /models">>}
    end.

%% ---- text ---------------------------------------------------------------

text(Value) when is_binary(Value) ->
    unicode:characters_to_list(Value);
text(Value) ->
    Value.

binary(Value) when is_binary(Value) ->
    Value;
binary(Value) ->
    unicode:characters_to_binary(text(Value)).
