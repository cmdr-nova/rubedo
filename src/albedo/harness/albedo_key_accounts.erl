-module(albedo_key_accounts).
%% Key credentials shared by compatible providers. Environment values are never persisted.
-export([env/3, label/1, resolve/3, at/2, limited/5, identity/1, providers/0]).

%% The extensions whose API keys are stored as accounts, so one key can be
%% pinned, rotated, or shared by several profiles. The client keeps its own
%% copy (cli/internal/tui/login_profile.go `keyAccountExtensions`); a provider
%% added here must be added there too, or /login writes its key into the
%% profile instead.
providers() ->
    [
        <<"openai">>,
        <<"opencode-go">>,
        <<"perplexity">>,
        <<"mistral">>,
        %% A GitHub token is a key: pasting one stores it under `github-copilot`,
        %% the store the extension reads beside GITHUB_TOKEN.
        <<"github-copilot">>
    ].

label(Key) -> 'albedo@harness@rotation':key_label(Key).

identity(#{<<"_albedo_account_id">> := Id}) -> Id;
identity(Value) -> label(maps:get(<<"apiKey">>, Value)).

env(Home, Store, Endpoint0) ->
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
                albedo_models:env_names(
                    filename:join(unicode:characters_to_list(Home), "models.json"), Endpoint
                )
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
                <<"limitedUntil">> => albedo_accounts:noted(Store, Id)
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
                maps:get(<<"extension">>, Profile, <<"openai">>) =:= Store,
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

resolve(Home, Store, Profile) ->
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
                    Env = env(Home, Store, Endpoint),
                    case maps:get(<<"apiKey">>, Saved, <<>>) of
                        <<_, _/binary>> = Key ->
                            {ok, [
                                #{
                                    <<"type">> => <<"key">>,
                                    <<"apiKey">> => Key,
                                    <<"endpoint">> => Endpoint,
                                    <<"label">> => Profile,
                                    <<"source">> => <<"inline">>,
                                    <<"_albedo_account_id">> => label(Key)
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

limited(Home, Store, Profile, Account, Lasting) ->
    Until =
        erlang:system_time(millisecond) +
            case Lasting of
                true -> 900000;
                false -> 30000
            end,
    Id = identity(Account),
    Marked =
        case maps:get(<<"source">>, Account, <<"saved">>) of
            <<"saved">> ->
                albedo_accounts:mark(
                    albedo_credentials:creds_path(Home),
                    Store,
                    fun(V) -> identity(V) =:= Id end,
                    Until
                );
            _ ->
                albedo_accounts:note(Store, Id, Until),
                {ok, []}
        end,
    case Marked of
        {error, _} = Error ->
            Error;
        {ok, _} ->
            Now = erlang:system_time(millisecond),
            Next =
                case resolve(Home, Store, Profile) of
                    {ok, Values} ->
                        [V || V <- Values, identity(V) =/= Id, not albedo_accounts:limited(V, Now)];
                    _ ->
                        []
                end,
            Name =
                case Next of
                    [V | _] -> maps:get(<<"label">>, V, identity(V));
                    [] -> <<>>
                end,
            {ok,
                {limited, maps:get(<<"label">>, Account, Id), albedo_accounts:local_time(Until),
                    Name, Lasting}}
    end.
