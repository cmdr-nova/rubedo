-module(albedo_key_accounts).
%% Key credentials shared by compatible providers. Environment values are never persisted.
-export([
    env/4,
    label/1,
    resolve/4,
    at/2,
    identity/1,
    providers/0,
    fields/1,
    remember/3,
    environment/2,
    resolve_checked/4,
    stored_checked/2,
    selected/1,
    mark_selected/6
]).

%% The extensions whose API keys are stored as accounts, so one key can be
%% pinned, rotated, or shared by several profiles. The client keeps its own
%% copy (cli/internal/tui/login_profile.go `keyAccountExtensions`); a provider
%% added here must be added there too, or /login writes its key into the
%% profile instead.
providers() ->
    [
        <<"openai">>,
        <<"anthropic-api">>,
        <<"opencode-go">>,
        <<"perplexity">>,
        <<"mistral">>,
        %% A GitHub token is a key: pasting one stores it under `github-copilot`,
        %% the store the extension reads beside GITHUB_TOKEN.
        <<"github-copilot">>
    ].

label(Key) -> 'albedo@harness@sdk@rotation':key_label(Key).

identity(#{<<"_albedo_account_id">> := Id}) -> Id;
identity(Value) -> label(maps:get(<<"apiKey">>, Value)).

%% Lookups is the runtime's `key_environment.KeyEnvironment`, which names the
%% catalog variables for every store that does not name its own.
env(Home, Store, Endpoint0, Lookups) ->
    Endpoint =
        case {Store, Endpoint0} of
            {<<"opencode-go">>, <<>>} -> <<"https://opencode.ai/inference/go/v1">>;
            _ -> Endpoint0
        end,
    CatalogVars =
        case Store of
            <<"opencode-go">> ->
                [<<"OPENCODE_GO_API_KEY">>, <<"OPENCODE_API_KEY">>];
            %% models.dev names no endpoint for Mistral, so its variable is not
            %% found by endpoint.
            <<"mistral">> ->
                [<<"MISTRAL_API_KEY">>];
            _ ->
                'albedo@harness@sdk@key_environment':names(Lookups, Home, Endpoint)
        end,
    Vars = lists:usort(CatalogVars ++ referenced_env(Home, Store, Endpoint0)),
    [
        begin
            Id = <<"env:", Var/binary>>,
            #{
                <<"type">> => <<"key">>,
                <<"apiKey">> => unicode:characters_to_binary(Value),
                <<"endpoint">> => Endpoint,
                <<"label">> => <<"$", Var/binary>>,
                <<"_albedo_account_id">> => Id,
                <<"source">> => <<"env">>,
                <<"limitedUntil">> => 'albedo@harness@sdk@accounts':noted(Store, Id)
            }
        end
     || Var <- Vars,
        is_binary(Var),
        Var =/= <<>>,
        Value <- [os:getenv(binary_to_list(Var))],
        is_list(Value),
        Value =/= []
    ].

referenced_env(Home, Store, Endpoint) ->
    case albedo_credentials:config(Home) of
        {ok, Config} ->
            Profiles =
                case maps:find(<<"providers">>, Config) of
                    {ok, Values} -> maps:values(Values);
                    error -> [Config]
                end,
            lists:usort([
                Var
             || Profile <- Profiles,
                is_map(Profile),
                maps:get(
                    <<"extension">>, Profile, 'albedo@harness@sdk@profiles':default_extension()
                ) =:= Store,
                maps:get(<<"baseUrl">>, Profile, <<>>) =:= Endpoint,
                <<"env:", Var/binary>> <- profile_ids(Profile),
                Var =/= <<>>
            ]);
        _ ->
            []
    end.

profile_ids(Profile) ->
    case maps:get(<<"accountId">>, Profile, null) of
        Id when is_binary(Id) -> [Id];
        _ ->
            case maps:get(<<"accountIds">>, Profile, null) of
                Ids when is_list(Ids) -> Ids;
                _ -> []
            end
    end.

resolve(Home, Store, Profile, Lookups) ->
    albedo_settings_lock:with_lock(
        Home,
        fun() ->
            case albedo_credentials:config(Home) of
                {ok, Config} ->
                    Saved =
                        case maps:find(<<"providers">>, Config) of
                            {ok, Profiles} -> maps:get(Profile, Profiles, #{});
                            error when Profile =:= <<"default">> -> Config;
                            error -> #{}
                        end,
                    Endpoint = maps:get(<<"baseUrl">>, Saved, <<>>),
                    Stored =
                        case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
                            {ok, Accounts} -> albedo_credentials:values(Accounts, Store);
                            _ -> []
                        end,
                    Keys = [V || #{<<"type">> := <<"key">>} = V <- Stored],
                    Env = env(Home, Store, Endpoint, Lookups),
                    case maps:get(<<"apiKey">>, Saved, <<>>) of
                        <<_, _/binary>> = Key ->
                            {ok, [
                                #{
                                    <<"type">> => <<"key">>,
                                    <<"apiKey">> => Key,
                                    <<"endpoint">> => Endpoint,
                                    <<"label">> => Profile,
                                    <<"source">> => <<"inline">>,
                                    <<"_albedo_account_id">> => label(Key),
                                    <<"limitedUntil">> => 'albedo@harness@sdk@accounts':noted(Store, label(Key))
                                }
                            ]};
                        _ ->
                            case
                                {
                                    maps:get(<<"accountId">>, Saved, null),
                                    maps:get(<<"accountIds">>, Saved, null)
                                }
                            of
                                {null, null} -> {ok, lists:sublist(Env, 1)};
                                _ -> albedo_credentials:bound_values(Home, Profile, Keys ++ Env)
                            end
                    end;
                _ ->
                    {error, <<"Provider profile is unavailable; run /login">>}
            end
        end,
        fun() -> {error, <<"Credential store is busy">>} end
    ).

%% The accounts saved for Endpoint or for no endpoint; an empty Endpoint keeps
%% them all. Only a profile that names an account may send it elsewhere.
at(Endpoint, Values) ->
    case root(Endpoint) of
        <<>> ->
            Values;
        Root ->
            [V || V <- Values, lists:member(root(maps:get(<<"endpoint">>, V, <<>>)), [<<>>, Root])]
    end.

root(Url) when is_binary(Url) -> string:trim(Url, trailing, "/");
root(_) -> <<>>.

summary(Home, Store, Profile, Lookups, Account, Lasting, Until, Marked) ->
    Id = identity(Account),
    case Marked of
        {error, _} = Error ->
            Error;
        {ok, _} ->
            Now = erlang:system_time(millisecond),
            Next =
                case resolve(Home, Store, Profile, Lookups) of
                    {ok, Values} ->
                        [V || V <- Values, identity(V) =/= Id, not 'albedo@harness@sdk@accounts':limited(V, Now)];
                    _ ->
                        []
                end,
            Name =
                case Next of
                    [V | _] -> maps:get(<<"label">>, V, identity(V));
                    [] -> <<>>
                end,
            {ok,
                {limited, maps:get(<<"label">>, Account, Id), 'albedo@harness@sdk@accounts':local_time(Until),
                    Name, Lasting}}
    end.

%% These adapters keep native maps and storage errors behind the typed seam.
fields(Account) ->
    try
        Id = identity(Account),
        Endpoint = maps:get(<<"endpoint">>, Account, <<>>),
        Key = maps:get(<<"apiKey">>, Account),
        Label = maps:get(<<"label">>, Account, Id),
        true =
            is_binary(Id) andalso is_binary(Endpoint) andalso is_binary(Key) andalso
                is_binary(Label),
        {ok, {Id, Endpoint, Key, Label}}
    catch
        _:_ -> {error, <<"Account credential is invalid">>}
    end.

remember(Store, Session, Id) ->
    'albedo@harness@sdk@accounts':remember(Store, Session, Id),
    nil.

resolve_checked(Home, Store, Profile, Lookups) ->
    case normalize(resolve(Home, Store, Profile, Lookups)) of
        {ok, Values} -> validate_accounts(Values);
        Error -> Error
    end.

%% Ordering calls identity/1, so validate every candidate before it runs.
validate_accounts(Values) ->
    case lists:all(fun(Value) -> element(1, fields(Value)) =:= ok end, Values) of
        true -> {ok, Values};
        false -> {error, <<"Account credential is invalid">>}
    end.

normalize({ok, _} = Ok) -> Ok;
normalize({error, Message}) when is_binary(Message) -> {error, Message};
normalize(_) -> {error, <<"Credential store is unavailable">>}.

environment(Store, Var) ->
    case os:getenv(binary_to_list(Var)) of
        false ->
            none;
        Raw ->
            Value = unicode:characters_to_binary(string:trim(Raw)),
            case Value of
                <<>> ->
                    none;
                _ ->
                    Id = <<"env:", Var/binary>>,
                    {some, #{
                        <<"type">> => <<"key">>,
                        <<"apiKey">> => Value,
                        <<"endpoint">> => <<>>,
                        <<"label">> => <<"$", Var/binary>>,
                        <<"_albedo_account_id">> => Id,
                        <<"source">> => <<"env">>,
                        <<"limitedUntil">> => 'albedo@harness@sdk@accounts':noted(Store, Id),
                        <<"trimmed_env">> => true
                    }}
            end
    end.

mark_selected(Home, Store, Profile, Lookups, Account, Lasting) ->
    normalize(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                Until =
                    erlang:system_time(millisecond) +
                        case Lasting of
                            true -> 900000;
                            false -> 30000
                        end,
                Id = identity(Account),
                Key = maps:get(<<"apiKey">>, Account),
                Endpoint = maps:get(<<"endpoint">>, Account, <<>>),
                Marked =
                    case maps:get(<<"source">>, Account, <<"saved">>) of
                        <<"saved">> ->
                            'albedo@harness@sdk@accounts':mark_exact(
                                albedo_credentials:creds_path(Home),
                                Store,
                                fun(V) ->
                                    maps:get(<<"type">>, V, undefined) =:= <<"key">> andalso
                                        maps:get(<<"apiKey">>, V, undefined) =:= Key andalso
                                        identity(V) =:= Id andalso
                                        maps:get(<<"endpoint">>, V, <<>>) =:= Endpoint
                                end,
                                Until,
                                none
                            );
                        <<"env">> ->
                            <<"env:", Var/binary>> = Id,
                            case os:getenv(binary_to_list(Var)) of
                                false ->
                                    {error, <<"Account is unavailable or changed">>};
                                Raw ->
                                    Current = unicode:characters_to_binary(Raw),
                                    %% Direct fallback trims; catalog environment accounts retain raw values.
                                    case
                                        (case maps:get(<<"trimmed_env">>, Account, false) of
                                            true -> unicode:characters_to_binary(string:trim(Raw));
                                            false -> Current
                                        end) =:= Key
                                    of
                                        true ->
                                            'albedo@harness@sdk@accounts':note(Store, Id, Until),
                                            {ok, []};
                                        false ->
                                            {error, <<"Account is unavailable or changed">>}
                                    end
                            end;
                        <<"inline">> ->
                            case resolve(Home, Store, Profile, Lookups) of
                                {ok, [Current]} ->
                                    case
                                        maps:get(<<"source">>, Current, <<>>) =:= <<"inline">> andalso
                                            identity(Current) =:= Id andalso
                                            maps:get(<<"apiKey">>, Current, undefined) =:= Key andalso
                                            maps:get(<<"endpoint">>, Current, <<>>) =:= Endpoint
                                    of
                                        true ->
                                            'albedo@harness@sdk@accounts':note(Store, Id, Until),
                                            {ok, []};
                                        false ->
                                            {error, <<"Account is unavailable or changed">>}
                                    end;
                                _ ->
                                    {error, <<"Account is unavailable or changed">>}
                            end
                    end,
                summary(Home, Store, Profile, Lookups, Account, Lasting, Until, Marked)
            end,
            fun() -> {error, <<"Credential store is busy">>} end
        )
    ).

%% Reads snapshots only; providers keep their own endpoint and candidate policy.
stored_checked(Home, Store) ->
    normalize(
        albedo_settings_store:with_lock(Home, fun() ->
            Values =
                case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
                    {ok, Data} ->
                        [
                            V
                         || #{<<"type">> := <<"key">>, <<"apiKey">> := <<_, _/binary>>} = V <-
                                albedo_credentials:values(Data, Store)
                        ];
                    _ ->
                        []
                end,
            validate_accounts(Values)
        end)
    ).

selected(Account) -> maps:get(<<"selected">>, Account, false) =:= true.
