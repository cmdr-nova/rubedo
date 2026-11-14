-module(albedo_antigravity).
%% Antigravity's credential-store transaction and cache file primitives.
%% No SDK helper updates raw stored accounts under the settings lock, reads a
%% file's age, or reports why a cache replacement failed. Discovery, sign-in,
%% and request identity are Gleam.

-export([heal/3, stale/2, store/3]).

-define(KEY, <<"google-antigravity">>).

%% Reconciles one account's recorded limits with the provider's own quota
%% view, which a poll carries as [{Meter, UsedPercent, ResetsAt}] with the
%% readings it did not state left out. The report is the authority on its own
%% quota, so it both re-keys the legacy `limitedUntil` mark and corrects the
%% per-meter ones a 429 left behind.
heal(Home, AccountId, Readings) ->
    Path = albedo_credentials:creds_path(Home),
    albedo_settings_lock:with_lock(
        filename:dirname(Path),
        fun() ->
            case albedo_credentials:accounts(Path) of
                {ok, Data} ->
                    Stored = maps:get(?KEY, Data, []),
                    Values =
                        case Stored of
                            L when is_list(L) -> L;
                            One -> [One]
                        end,
                    Now = 'albedo@clock':system_ms(),
                    {Updated, Changed} = lists:mapfoldl(
                        fun(V, Acc) ->
                            case
                                is_map(V) andalso
                                    ('albedo@harness@extensions@antigravity@accounts':login_identity(
                                        V
                                    ) =:= AccountId orelse
                                        maps:get(<<"email">>, V, <<>>) =:= AccountId)
                            of
                                true -> reconciled(V, Readings, Now, Acc);
                                false -> {V, Acc}
                            end
                        end,
                        false,
                        Values
                    ),
                    case Changed of
                        true ->
                            Kept =
                                case Stored of
                                    L2 when is_list(L2) -> Updated;
                                    _ -> hd(Updated)
                                end,
                            albedo_credentials:put_accounts(Path, Data#{?KEY => Kept});
                        false ->
                            ok
                    end;
                _ ->
                    ok
            end
        end,
        fun() -> ok end
    ),
    nil.

reconciled(V, Readings, Now, Acc) ->
    % Keep malformed stored-map failures at the existing storage boundary.
    Meters = maps:get(<<"limitedMeters">>, V, #{}),
    _ = map_size(Meters),
    {RemoveGlobal, Marked} =
        'albedo@harness@extensions@antigravity@accounts':reconcile_marks(V, Readings, Now),
    Clean =
        case RemoveGlobal of
            true -> maps:remove(<<"limitedUntil">>, V);
            false -> V
        end,
    Final =
        case map_size(Marked) of
            0 -> maps:remove(<<"limitedMeters">>, Clean);
            _ -> Clean#{<<"limitedMeters">> => Marked}
        end,
    {Final, Acc orelse Final =/= V}.

%% Whether the cache file is missing or at least MaxAgeMs old.
stale(Home, MaxAgeMs) ->
    albedo_credentials:stale(path(Home, <<"antigravity.json">>), MaxAgeMs).

store(Home, Name, Text) ->
    case albedo_credentials:write(path(Home, Name), Text) of
        ok -> {ok, nil};
        {error, {rename, _}} -> {error, <<"Antigravity model cache could not be replaced">>};
        _ -> {error, <<"Antigravity model cache could not be written">>}
    end.

path(Home, Name) -> filename:join(unicode:characters_to_list(Home), Name).
