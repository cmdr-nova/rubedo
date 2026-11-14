-module(albedo_account_migration).
-export([run/1]).

-define(ALIBABA_URL, <<"https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1">>).
-define(OPENCODE_URL, <<"https://opencode.ai/inference/go/v1">>).

%% Startup holds the settings lock. The marker and both documents share one journal.
run(Home) ->
    case file:read_file_info(filename:join(Home, <<"config.json">>)) of
        {error, enoent} -> {ok, nil};
        _ -> migrate_existing(Home)
    end.

migrate_existing(Home) ->
    albedo_settings_store:guarded(fun() ->
        Config = albedo_settings_store:read(Home, <<"config.json">>),
        Creds = albedo_settings_store:read(Home, <<"creds.json">>),
        Upgrade = maps:get(<<"accountsVersion">>, Config, 0) < 2,
        Profiles = profiles(Config),
        Accounts0 = albedo_settings_store:object(<<"accounts">>, Creds),
        Accounts1 = identify_accounts(normalize_opencode(Accounts0)),
        Secrets = albedo_settings_store:object(<<"providers">>, Creds),
        {KeyProfiles, Accounts2, Remaining} = lists:foldl(
            fun migrate_key/2,
            {Profiles, Accounts1, Secrets},
            lists:sort(maps:to_list(Profiles))
        ),
        {NextProfiles, Accounts} =
            case Upgrade of
                true ->
                    {Converted, ConvertedAccounts, AlibabaIds} =
                        alibaba(Profiles, KeyProfiles, Accounts2, Secrets),
                    {
                        maps:map(
                            fun(Name, Profile) ->
                                bind_legacy(
                                    Name, Profile, Profiles, ConvertedAccounts, Secrets, AlibabaIds
                                )
                            end,
                            Converted
                        ),
                        ConvertedAccounts
                    };
                false ->
                    {KeyProfiles, Accounts2}
            end,
        NextConfig = (put_profiles(Config, NextProfiles))#{<<"accountsVersion">> => 2},
        NextSecrets = maps:filter(
            fun(Name, _) ->
                Profile = maps:get(Name, Profiles, #{}),
                not (Upgrade andalso maps:get(<<"extension">>, Profile, <<>>) =:= <<"alibaba">>)
            end,
            Remaining
        ),
        NextCreds = Creds#{<<"accounts">> => Accounts, <<"providers">> => NextSecrets},
        case {NextConfig, NextCreds} =:= {Config, Creds} of
            true ->
                ok;
            false ->
                albedo_settings_store:commit_group(
                    Home,
                    #{<<"config.json">> => NextConfig, <<"creds.json">> => NextCreds}
                )
        end,
        {ok, nil}
    end).

profiles(#{<<"providers">> := Profiles}) when is_map(Profiles) -> Profiles;
profiles(Config) ->
    case
        lists:any(
            fun(Key) -> maps:is_key(Key, Config) end,
            [<<"apiKey">>, <<"baseUrl">>, <<"model">>, <<"extension">>]
        )
    of
        true -> #{<<"default">> => Config};
        false -> #{}
    end.

put_profiles(#{<<"providers">> := _} = Config, Profiles) ->
    Config#{<<"providers">> := Profiles};
put_profiles(Config, Profiles) ->
    case maps:find(<<"default">>, Profiles) of
        {ok, Profile} -> Profile;
        error -> Config#{<<"providers">> => Profiles}
    end.

normalize_opencode(Accounts) ->
    case maps:find(<<"opencode-go">>, Accounts) of
        error ->
            Accounts;
        {ok, Stored} ->
            Values = [normalize_opencode_key(Value) || Value <- legacy_values(Stored)],
            albedo_credentials:put_values(Accounts, <<"opencode-go">>, Values)
    end.

normalize_opencode_key(#{<<"type">> := <<"oauth">>} = Value) ->
    Value;
normalize_opencode_key(Value) ->
    case legacy_key(Value) of
        <<>> ->
            Value;
        Key ->
            Endpoint = maps:get(<<"endpoint">>, Value, endpoint(Value, <<"opencode-go">>)),
            (maps:without([<<"key">>, <<"access">>, <<"baseUrl">>], Value))#{
                <<"type">> => <<"key">>,
                <<"apiKey">> => Key,
                <<"endpoint">> => Endpoint,
                <<"label">> => maps:get(<<"label">>, Value, <<"OpenCode Go">>)
            }
    end.

identify_accounts(Accounts) ->
    lists:foldl(
        fun(Store, Acc) ->
            Values = albedo_credentials:values(Acc, Store),
            albedo_credentials:put_values(Acc, Store, [identify(V) || V <- Values])
        end,
        Accounts,
        [
            <<"openai-codex">>,
            <<"anthropic">>,
            <<"google-antigravity">>,
            <<"opencode-go">>,
            <<"openai">>,
            <<"anthropic-api">>
        ]
    ).

identify(#{<<"_albedo_account_id">> := <<_, _/binary>>} = Value) ->
    Value;
identify(Value) ->
    Value#{
        <<"_albedo_account_id">> =>
            binary:encode_hex(crypto:strong_rand_bytes(16), lowercase)
    }.

migrate_key({Name, Profile}, {Profiles, Accounts, Secrets}) when is_map(Profile) ->
    Extension = maps:get(
        <<"extension">>, Profile, 'albedo@harness@sdk@profiles':default_extension()
    ),
    Key = profile_key(Name, Profile, Secrets),
    Supported = lists:member(Extension, [<<"openai">>, <<"opencode-go">>, <<"anthropic-api">>]),
    EndpointPresent =
        Extension =/= <<"anthropic-api">> orelse maps:get(<<"baseUrl">>, Profile, <<>>) =/= <<>>,
    case Supported andalso EndpointPresent andalso Key =/= <<>> of
        true ->
            {Id, NextAccounts} = save_key(
                Extension, endpoint(Profile, Extension), Key, Name, #{}, Accounts
            ),
            Next = (maps:without([<<"apiKey">>, <<"accountIds">>], Profile))#{
                <<"accountId">> => Id
            },
            {Profiles#{Name := Next}, NextAccounts, maps:remove(Name, Secrets)};
        false ->
            {Profiles, Accounts, Secrets}
    end;
migrate_key(_, State) ->
    State.

profile_key(Name, Profile, Secrets) ->
    case maps:get(<<"apiKey">>, Profile, <<>>) of
        <<_, _/binary>> = Key -> Key;
        _ -> maps:get(<<"apiKey">>, maps:get(Name, Secrets, #{}), <<>>)
    end.

endpoint(Profile, Extension) ->
    case maps:get(<<"baseUrl">>, Profile, <<>>) of
        <<_, _/binary>> = Url ->
            Url;
        _ ->
            case Extension of
                <<"alibaba">> -> ?ALIBABA_URL;
                <<"opencode-go">> -> ?OPENCODE_URL;
                <<"anthropic-api">> -> <<>>;
                _ -> <<"https://api.openai.com/v1">>
            end
    end.

save_key(Store, Endpoint, Key, Label, Original, Accounts) ->
    Values = albedo_credentials:values(Accounts, Store),
    case
        [
            V
         || V <- Values,
            maps:get(<<"endpoint">>, V, <<>>) =:= Endpoint,
            maps:get(<<"apiKey">>, V, <<>>) =:= Key
        ]
    of
        [Existing | _] ->
            {account_id(Existing), Accounts};
        [] ->
            Value = identify((maps:without([<<"key">>, <<"access">>, <<"baseUrl">>], Original))#{
                <<"type">> => <<"key">>,
                <<"apiKey">> => Key,
                <<"endpoint">> => Endpoint,
                <<"label">> => maps:get(<<"label">>, Original, Label)
            }),
            {account_id(Value), albedo_credentials:put_values(Accounts, Store, Values ++ [Value])}
    end.

account_id(Value) -> maps:get(<<"_albedo_account_id">>, Value).

bind(Profile, Ids) ->
    case lists:uniq(Ids) of
        [] -> Profile;
        [Id] -> (maps:remove(<<"accountIds">>, Profile))#{<<"accountId">> => Id};
        Many -> (maps:remove(<<"accountId">>, Profile))#{<<"accountIds">> => Many}
    end.

explicit(Profile) ->
    maps:get(<<"accountId">>, Profile, null) =/= null orelse
        maps:get(<<"accountIds">>, Profile, null) =/= null.

bind_legacy(Name, Profile, OriginalProfiles, Accounts, Secrets, AlibabaIds) when is_map(Profile) ->
    Original = maps:get(Name, OriginalProfiles),
    Extension = maps:get(
        <<"extension">>, Original, 'albedo@harness@sdk@profiles':default_extension()
    ),
    case explicit(Original) of
        true ->
            Profile;
        false ->
            %% The old pools reached every key; each keeps only those saved
            %% for its own endpoint.
            Ids =
                case Extension of
                    <<"alibaba">> ->
                        Here = [
                            account_id(V)
                         || V <- 'albedo@harness@sdk@key_accounts':at(
                                endpoint(Original, Extension),
                                albedo_credentials:values(Accounts, <<"openai">>)
                            )
                        ],
                        [
                            Id
                         || Id <- AlibabaIds,
                            lists:member(Id, Here) orelse string:prefix(Id, <<"env:">>) =/= nomatch
                        ];
                    <<"opencode-go">> ->
                        Own =
                            case profile_key(Name, Original, Secrets) of
                                <<>> -> [];
                                _ -> [maps:get(<<"accountId">>, Profile)]
                            end,
                        Here = 'albedo@harness@sdk@key_accounts':at(
                            endpoint(Original, Extension),
                            albedo_credentials:values(Accounts, <<"opencode-go">>)
                        ),
                        Own ++ [account_id(V) || V <- Here] ++
                            env_ids(["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"]);
                    _ ->
                        case profile_key(Name, Original, Secrets) of
                            <<>> ->
                                [
                                    account_id(V)
                                 || V <- albedo_credentials:values(Accounts, store(Extension))
                                ];
                            _ ->
                                []
                        end
                end,
            case Ids of
                [] -> Profile;
                _ -> bind(maps:without([<<"accountId">>, <<"accountIds">>], Profile), Ids)
            end
    end;
bind_legacy(_, Profile, _, _, _, _) ->
    Profile.

store(<<"codex">>) -> <<"openai-codex">>;
store(<<"claude">>) -> <<"anthropic">>;
store(<<"antigravity">>) -> <<"google-antigravity">>;
store(_) -> <<"__no_legacy_rotation__">>.

alibaba(Original, Profiles, Accounts, Secrets) ->
    Entries = [
        {Name, Profile}
     || {Name, #{<<"extension">> := <<"alibaba">>} = Profile} <-
            lists:sort(maps:to_list(Original))
    ],
    Legacy = legacy_values(maps:get(<<"alibaba">>, Accounts, [])),
    {WithKeys, KeyIds} = lists:foldl(
        fun({Name, Profile}, {Acc, Ids}) ->
            case profile_key(Name, Profile, Secrets) of
                <<>> ->
                    {Acc, Ids};
                Key ->
                    {Id, Next} = save_key(
                        <<"openai">>, endpoint(Profile, <<"alibaba">>), Key, Name, #{}, Acc
                    ),
                    {Next, Ids ++ [Id]}
            end
        end,
        {Accounts, []},
        Entries
    ),
    {AllAccounts, AllIds} = lists:foldl(
        fun(Value, {Acc, Ids}) ->
            case legacy_key(Value) of
                <<>> ->
                    {Acc, Ids};
                Key ->
                    {Id, Next} = save_key(
                        <<"openai">>, endpoint(Value, <<"alibaba">>), Key, <<"Alibaba">>, Value, Acc
                    ),
                    {Next, Ids ++ [Id]}
            end
        end,
        {WithKeys, KeyIds},
        Legacy
    ),
    Converted = lists:foldl(
        fun({Name, Profile}, Acc) ->
            Acc#{
                Name := (maps:remove(<<"apiKey">>, Profile))#{
                    <<"extension">> => <<"openai">>,
                    <<"baseUrl">> => endpoint(Profile, <<"alibaba">>),
                    <<"protocol">> => <<"chat_completions">>
                }
            }
        end,
        Profiles,
        Entries
    ),
    {Converted, maps:remove(<<"alibaba">>, AllAccounts),
        AllIds ++ env_ids(["ALIBABA_API_KEY", "DASHSCOPE_API_KEY"])}.

legacy_values(Values) when is_list(Values) -> [legacy_value(V) || V <- Values];
legacy_values(Value) -> [legacy_value(Value)].
legacy_value(Value) when is_map(Value) -> Value;
legacy_value(Key) when is_binary(Key) -> #{<<"apiKey">> => Key};
legacy_value(_) -> #{}.

legacy_key(Value) ->
    maps:get(<<"apiKey">>, Value, maps:get(<<"key">>, Value, maps:get(<<"access">>, Value, <<>>))).

env_ids(Names) ->
    [
        <<"env:", (list_to_binary(Name))/binary>>
     || Name <- Names,
        Value <- [os:getenv(Name)],
        is_list(Value),
        Value =/= []
    ].
