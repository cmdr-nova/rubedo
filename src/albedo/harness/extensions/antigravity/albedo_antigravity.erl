-module(albedo_antigravity).
%% Antigravity credentials and request identity.

-export([
    heal/3,
    encode/1,
    session_number/1,
    uuid/1,
    call_id/0,
    user_agent/1,
    discovered/1,
    refresh/1,
    reload/1,
    exchange/4,
    discover/3,
    account_id/1,
    client_id/0,
    client_secret/0,
    offered/1
]).

-define(KEY, <<"google-antigravity">>).
-define(CLIENT_ID,
    <<"MTA3MTAwNjA2MDU5MS10bWhzc2luMmgyMWxjcmUyMzV2dG9sb2poNGc0MDNlcC5hcHBzLmdvb2dsZXVzZXJjb250ZW50LmNvbQ==">>
).
-define(CLIENT_SECRET, <<"R09DU1BYLUs1OEZXUjQ4NkxkTEoxbUxCOHNYQzR6NnFEQWY=">>).
-define(CATALOG, "antigravity.json").
-define(CATALOG_MAX_AGE_MS, 21600000).
-define(REFRESH_PROCESS, albedo_antigravity_refresh).
-define(DEFAULT_VERSION, <<"2.16.0">>).
-define(ENDPOINT, "https://daily-cloudcode-pa.googleapis.com").
-define(MANIFEST_URL,
    "https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/manifest/latest-arm64-mac.yml"
).
%% The account's stable id: its email, or a hash of its refresh token.
account_id(Credential) ->
    case albedo_google_oauth:identity(Credential) of
        {email, Email} ->
            Email;
        {refresh, Refresh} ->
            'albedo@harness@credentials':fingerprint(Refresh)
    end.

%% ---- sign-in ------------------------------------------------------------

client_id() -> base64:decode(?CLIENT_ID).
client_secret() -> base64:decode(?CLIENT_SECRET).

app() ->
    #{
        name => <<"Antigravity">>,
        client_id => client_id(),
        client_secret => client_secret()
    }.

%% Endpoints is the Gleam record {endpoints, TokenUrl, UserinfoUrl, CloudCodeUrl}.
exchange(Code, Redirect, Progress, {endpoints, TokenUrl, UserinfoUrl, _} = Endpoints) ->
    maybe
        {ok, #{<<"access">> := Access} = Tokens} ?=
            albedo_google_oauth:exchange(app(), TokenUrl, Code, Redirect),
        Progress(<<"getting user info">>),
        Email = albedo_google_oauth:email(UserinfoUrl, Access),
        {ok, Project} ?= discover(Access, Endpoints, Progress, Email),
        {ok, maps:merge(Email, Tokens#{<<"type">> => <<"oauth">>, <<"projectId">> => Project})}
    end.

%% Finds the account's Cloud Code Assist project, provisioning the free tier
%% first when the account has none, as the Antigravity IDE does.
discover(Access, Endpoints, Progress) ->
    discover(Access, Endpoints, Progress, #{}).

discover(Access, {endpoints, _, _, CloudCode}, Progress, Email) ->
    'albedo@harness@extensions@antigravity@provision':discover(
        {context, CloudCode, Access, maps:get(<<"email">>, Email, <<>>), sign_in_user_agent()},
        Progress
    ).

%% How /login lists a stored Antigravity account.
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
                                    (account_id(V) =:= AccountId orelse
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

%% ---- request identity ---------------------------------------------------

encode(Value) -> json:encode(Value).

%% The negative decimal session number the antigravity/hub client sends:
%% the first 63 bits of a SHA-256 digest.
session_number(Seed) ->
    <<Value:64, _/binary>> = crypto:hash(sha256, Seed),
    <<"-", (integer_to_binary(Value band ((1 bsl 63) - 1)))/binary>>.

uuid(Seed) ->
    <<A:32, B:16, _:4, C:12, _:2, D:14, E:48, _/binary>> = crypto:hash(sha256, Seed),
    iolist_to_binary(
        io_lib:format(
            "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
            [A, B, C, 16#8000 bor D, E]
        )
    ).

call_id() ->
    <<"call_", (binary:encode_hex(crypto:strong_rand_bytes(9), lowercase))/binary>>.

%% The backend gates newer models on this client version; os and arch are
%% pinned to the reference darwin/arm64 build regardless of the host.
user_agent(Home) ->
    user_agent_for(effective_version(cached_version(Home))).

sign_in_user_agent() ->
    user_agent_for(effective_version(?DEFAULT_VERSION)).

effective_version(Fallback) ->
    case os:getenv("ALBEDO_ANTIGRAVITY_VERSION") of
        Pinned when is_list(Pinned), Pinned =/= "" -> unicode:characters_to_binary(Pinned);
        _ -> Fallback
    end.

cached_version(Home) ->
    case albedo_credentials:read_json(catalog_path(Home)) of
        {ok, #{<<"version">> := <<_, _/binary>> = Version}} -> Version;
        _ -> ?DEFAULT_VERSION
    end.

%% ---- model discovery ----------------------------------------------------

%% Model ids and their model_enum labels change server-side, so the
%% catalog is whatever fetchAvailableModels last reported.
discovered(Home) -> file:read_file(catalog_path(Home)).

catalog_path(Home) -> filename:join(unicode:characters_to_list(Home), ?CATALOG).

refresh(Home) ->
    Path = catalog_path(Home),
    case albedo_credentials:stale(Path, ?CATALOG_MAX_AGE_MS) of
        false ->
            nil;
        true ->
            Pid = spawn(fun() -> reload(Home) end),
            try register(?REFRESH_PROCESS, Pid) of
                true -> nil
            catch
                _:_ ->
                    exit(Pid, kill),
                    nil
            end
    end.

reload(Home) ->
    try
        case 'albedo@harness@extensions@antigravity@accounts':discovery(Home) of
            {ok, {account, {tokens, Token, _, _}, _, _, _, _}} ->
                Version = manifest_version(),
                case fetch_models(Token, Version) of
                    {ok, Models, Renamed} ->
                        store(catalog_path(Home), #{
                            <<"version">> => Version,
                            <<"models">> => Models,
                            <<"renamed">> => Renamed
                        });
                    Error ->
                        Error
                end;
            Error ->
                Error
        end
    catch
        _:_ -> {error, <<"Antigravity model discovery failed">>}
    end.

manifest_version() ->
    Headers = [{"user-agent", "electron-builder"}, {"cache-control", "no-cache"}],
    try
        {ok, {200, _, Body}} = albedo_http:get(?MANIFEST_URL, Headers, 5000, 5000),
        {match, [Version]} = re:run(
            Body,
            <<"^\\s*version\\s*:\\s*['\"]?(\\d+\\.\\d+\\.\\d+)">>,
            [multiline, {capture, all_but_first, binary}]
        ),
        Version
    catch
        _:_ -> ?DEFAULT_VERSION
    end.

fetch_models(Token, Version) ->
    Headers = [
        {"authorization", "Bearer " ++ binary_to_list(Token)},
        {"user-agent", binary_to_list(user_agent_for(Version))}
    ],
    case
        albedo_http:post(
            ?ENDPOINT "/v1internal:fetchAvailableModels",
            Headers,
            "application/json",
            <<"{}">>,
            15000,
            10000
        )
    of
        {ok, {200, _, Body}} ->
            case json:decode(Body) of
                #{<<"models">> := Models} = Response when is_map(Models) ->
                    Renamed = maps:fold(
                        fun
                            (Old, #{<<"newModelId">> := <<_, _/binary>> = New}, Acc) ->
                                Acc#{Old => New};
                            (_, _, Acc) ->
                                Acc
                        end,
                        #{},
                        case maps:get(<<"deprecatedModelIds">>, Response, #{}) of
                            D when is_map(D) -> D;
                            _ -> #{}
                        end
                    ),
                    Live = maps:without(maps:keys(Renamed), Models),
                    Order =
                        case recommended(Response) of
                            [] -> lists:sort(maps:keys(Live));
                            Ids -> Ids
                        end,
                    {ok,
                        lists:filtermap(
                            fun(Id) -> offered({Id, maps:get(Id, Live, undefined)}) end, Order
                        ),
                        Renamed};
                _ ->
                    {error, <<"Antigravity model discovery response is invalid">>}
            end;
        {ok, {Status, _, _}} ->
            {error,
                iolist_to_binary(
                    io_lib:format("Antigravity model discovery failed (~B)", [Status])
                )};
        _ ->
            {error, <<"Antigravity model discovery failed">>}
    end.

%% The ids the real client's agent picker shows, in its order.
recommended(#{<<"agentModelSorts">> := [#{<<"groups">> := Groups} | _]}) when is_list(Groups) ->
    lists:append([Ids || #{<<"modelIds">> := Ids} <- Groups, is_list(Ids)]);
recommended(_) ->
    [].

user_agent_for(Version) ->
    <<"antigravity/hub/", Version/binary,
        " (aidev_client; os_type=darwin; arch=arm64; cl=963137146)">>.

%% Chat models only: internal, disabled, autocomplete (tab_*), and unnamed tier aliases
%% are not agent models.
offered(
    {Id, #{<<"displayName">> := <<_, _/binary>> = Name, <<"maxTokens">> := Context} = Model}
) when
    is_integer(Context)
->
    case
        maps:get(<<"isInternal">>, Model, false) =:= true orelse
            maps:get(<<"disabled">>, Model, false) =:= true orelse
            lists:member(Id, [<<"chat_20706">>, <<"chat_23310">>])
    of
        true ->
            false;
        false ->
            Output =
                case maps:get(<<"maxOutputTokens">>, Model, 64000) of
                    N when is_integer(N), N > 0 -> N;
                    _ -> 64000
                end,
            Entry = #{
                <<"id">> => Id,
                <<"name">> => Name,
                <<"context">> => Context,
                <<"output">> => Output,
                <<"images">> => maps:get(<<"supportsImages">>, Model, false) =:= true
            },
            {true,
                case maps:get(<<"model">>, Model, undefined) of
                    <<_, _/binary>> = Enum -> Entry#{<<"modelEnum">> => Enum};
                    _ -> Entry
                end}
    end;
offered(_) ->
    false.

store(Path, Data) ->
    case albedo_credentials:write(Path, Data) of
        ok -> {ok, nil};
        {error, {rename, _}} -> {error, <<"Antigravity model cache could not be replaced">>};
        _ -> {error, <<"Antigravity model cache could not be written">>}
    end.
