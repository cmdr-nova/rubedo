-module(albedo_openai_auth).
%% Atomic revoked-account/profile pruning.
-export([codex_revoke/4]).
-define(STORE, <<"openai-codex">>).

credentials(Data) -> albedo_credentials:oauth(Data, ?STORE).

%% Drops the account whose access token the server rejected, so the next turn
%% picks a sibling or asks for /login instead of replaying a revoked token.
%% Returns the removed account's email, or <<>> when none is recorded.
codex_revoke(Home0, PublicId, Access, Refresh) ->
    Path = albedo_credentials:creds_path(Home0),
    case
        albedo_settings_lock:with_lock(
            filename:dirname(Path),
            fun() -> remove_snapshot(Path, PublicId, Access, Refresh) end,
            fun() -> {error, <<"credential store is busy">>} end
        )
    of
        {ok, Email} when is_binary(Email) -> {ok, Email};
        {error, Reason} when is_binary(Reason) -> {error, Reason};
        _ -> {error, <<"could not remove revoked Codex credential">>}
    end.

remove_snapshot(Path, PublicId, Access, Refresh) ->
    case albedo_credentials:accounts(Path) of
        {ok, Data} ->
            Values = credentials(Data),
            Revoked = fun(Value) ->
                maps:get(<<"access">>, Value, <<>>) =:= Access andalso
                    maps:get(<<"refresh">>, Value, <<>>) =:= Refresh andalso
                    (PublicId =:= <<>> orelse
                        maps:get(<<"_albedo_account_id">>, Value, <<>>) =:= PublicId)
            end,
            case lists:partition(Revoked, Values) of
                {[], _} ->
                    {ok, <<>>};
                {[Removed | _] = Rejected, Kept} ->
                    Ids = [Id || #{<<"_albedo_account_id">> := Id} <- Rejected],
                    case
                        remove_accounts(
                            Path, albedo_credentials:put_values(Data, ?STORE, Kept), Ids
                        )
                    of
                        ok ->
                            {ok, 'albedo@harness@extensions@codex@accounts':public_email(Removed)};
                        {error, _} ->
                            {error, <<"could not remove revoked Codex credential">>}
                    end
            end;
        {error, enoent} ->
            {ok, <<>>};
        {error, _} ->
            {error, <<"stored Codex credentials are unreadable">>}
    end.

remove_accounts(Path, Accounts, RemovedIds) ->
    Home = unicode:characters_to_binary(filename:dirname(Path)),
    try
        Config = albedo_settings_store:read(Home, <<"config.json">>),
        Creds = albedo_settings_store:read(Home, <<"creds.json">>),
        Profiles = maps:get(<<"providers">>, Config, #{}),
        Updated = maps:map(fun(_, Profile) -> prune_rotation(Profile, RemovedIds) end, Profiles),
        Documents = #{<<"creds.json">> => Creds#{<<"accounts">> => Accounts}},
        Next =
            case Updated =:= Profiles of
                true -> Documents;
                false -> Documents#{<<"config.json">> => Config#{<<"providers">> => Updated}}
            end,
        albedo_settings_store:commit_group(Home, Next)
    catch
        _:_ -> {error, <<"could not remove revoked Codex credential">>}
    end.

prune_rotation(Profile, RemovedIds) ->
    case maps:get(<<"accountIds">>, Profile, null) of
        Ids when is_list(Ids), Ids =/= [] ->
            case [Id || Id <- Ids, not lists:member(Id, RemovedIds)] of
                [] -> maps:remove(<<"accountIds">>, Profile#{<<"accountId">> => hd(Ids)});
                Kept -> Profile#{<<"accountIds">> => Kept}
            end;
        _ ->
            Profile
    end.
