-module(albedo_provider).
%% The parts every model provider spells the same way: reading a profile's
%% saved settings, listing a store's credentials, resolving the endpoint a
%% profile names, and the plain JSON posts a sign-in makes.
%%
%% A provider keeps what is its own (its wire, its token exchange, its model
%% facts) and calls these for the rest, so a fix here reaches all of them.

-export([
    text/1,
    binary/1,
    decode/1,
    trimmed/1,
    optional_binary/1,
    first_nonempty/1,
    positive_int/2,
    profile_settings/2,
    store_profiles/2,
    names_endpoint/3,
    saved_values/2,
    env_values/3,
    selected/1,
    unlimited_first/1,
    post_json/2,
    post_form/2,
    urlencode/1,
    fingerprint/1
]).

-define(FETCH_TIMEOUT_MS, 10000).
-define(CONNECT_TIMEOUT_MS, 5000).

%% ---- values -------------------------------------------------------------

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) when is_list(Value) -> Value.

binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
binary(Value) when is_binary(Value) -> Value.

decode(Body) ->
    try
        json:decode(iolist_to_binary(Body))
    catch
        _:_ -> invalid
    end.

%% A url as a provider names it: no trailing slash, no surrounding space.
trimmed(Url) ->
    string:trim(binary(Url), trailing, "/").

optional_binary(Value) when is_binary(Value), Value =/= <<>> -> Value;
optional_binary(_) -> <<>>.

first_nonempty([]) -> <<>>;
first_nonempty([<<_, _/binary>> = Value | _]) -> Value;
first_nonempty([_ | Rest]) -> first_nonempty(Rest).

positive_int(Value, _) when is_integer(Value), Value > 0 -> Value;
positive_int(Value, _) when is_float(Value), Value > 0 -> round(Value);
positive_int(_, Default) -> Default.

%% A non-secret name for a credential: the first eight hex characters of its
%% SHA-256, which is also how a saved key account is labelled.
fingerprint(<<>>) ->
    <<>>;
fingerprint(Token) ->
    albedo_key_accounts:label(binary(Token)).

%% ---- profiles and credentials -------------------------------------------

%% One profile's saved settings, or an empty map.
profile_settings(Home, Profile) ->
    try albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := #{Profile := Saved}}} when is_map(Saved) -> Saved;
        _ -> #{}
    catch
        _:_ -> #{}
    end.

%% Every profile that uses `Store`, as {Name, Settings}.
store_profiles(Home, Store) ->
    try albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := Providers}} when is_map(Providers) ->
            [
                {Name, Settings}
             || {Name, Settings} <- maps:to_list(Providers),
                is_map(Settings),
                maps:get(<<"extension">>, Settings, <<>>) =:= Store
            ];
        _ ->
            []
    catch
        _:_ -> []
    end.

%% Whether a profile of `Store` names `Endpoint` as its base url.
names_endpoint(Home, Store, Endpoint) ->
    lists:any(
        fun({_Name, Settings}) ->
            trimmed(maps:get(<<"baseUrl">>, Settings, <<>>)) =:= Endpoint
        end,
        store_profiles(Home, Store)
    ).

%% The store's saved credentials, in file order.
saved_values(Home, Store) ->
    try albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} -> [Value || Value <- albedo_credentials:values(Data, Store), is_map(Value)];
        _ -> []
    catch
        _:_ -> []
    end.

%% Credentials a provider reads from the daemon's environment.
env_values(Home, Store, Endpoint) ->
    albedo_key_accounts:env(Home, Store, Endpoint).

%% The saved credentials a person marked selected, or all of them.
selected(Values) ->
    case [Value || Value <- Values, maps:get(<<"selected">>, Value, false) =:= true] of
        [] -> Values;
        Chosen -> Chosen
    end.

%% The credentials that are not carrying a recorded limit, then the rest: a
%% provider tries this order so a rate-limited account is not chosen first.
unlimited_first(Values) ->
    Now = erlang:system_time(millisecond),
    lists:filter(fun(Value) -> not albedo_accounts:limited(Value, Now) end, Values) ++
        lists:filter(fun(Value) -> albedo_accounts:limited(Value, Now) end, Values).

%% ---- plain requests -----------------------------------------------------

post_json(Url, Body) ->
    albedo_http:post(
        Url,
        json_headers(),
        "application/json",
        Body,
        ?FETCH_TIMEOUT_MS,
        ?CONNECT_TIMEOUT_MS
    ).

post_form(Url, Form) ->
    albedo_http:post(
        Url,
        json_headers(),
        "application/x-www-form-urlencoded",
        Form,
        ?FETCH_TIMEOUT_MS,
        ?CONNECT_TIMEOUT_MS
    ).

urlencode(Pairs) ->
    iolist_to_binary(lists:join("&", [[quote(Key), $=, quote(Value)] || {Key, Value} <- Pairs])).

quote(Value) ->
    unicode:characters_to_binary(uri_string:quote(text(Value))).

json_headers() ->
    [{"accept", "application/json"}, {"user-agent", "albedo"}].
