-module(albedo_antigravity).
%% Antigravity credentials and request identity.

-export([
    limit/1, limit/2,
    meter_of/1, meter_of/2,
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
%% Used when a quota response names no reset time.
-define(DEFAULT_LIMIT_MS, 900000).
%% Used when a rate limit names no retry delay.
-define(RATE_LIMIT_MS, 30000).
%% Limits longer than this are not worth waiting on.
-define(BRIEF_MS, 300000).

%% ---- account limit response decoding ------------------------------------

meter_of(undefined) -> undefined;
meter_of(<<>>) -> undefined;
meter_of(<<"claude-", _/binary>>) -> <<"claude">>;
meter_of(<<"gpt-oss-", _/binary>>) -> <<"gpt-oss">>;
meter_of(<<"claude">>) -> <<"claude">>;
meter_of(<<"gpt-oss">>) -> <<"gpt-oss">>;
meter_of(<<"gemini">>) -> <<"gemini">>;
meter_of(Text) when is_binary(Text) -> <<"gemini">>;
meter_of(Text) when is_list(Text) -> meter_of(unicode:characters_to_binary(Text));
meter_of(_) -> undefined.

meter_of(Model, Fallback) ->
    case meter_of(Model) of
        undefined -> meter_of(Fallback);
        Meter -> Meter
    end.

%% Google explains a 429 in google.rpc details: an ErrorInfo reason with an
%% optional reset in its metadata, and a RetryInfo delay.
limit(Body) -> limit(Body, undefined).

limit(Body, {some, Fallback}) ->
    limit(Body, Fallback);
limit(Body, none) ->
    limit(Body, undefined);
limit(Body, Fallback) ->
    try json:decode(unicode:characters_to_binary(Body)) of
        #{<<"error">> := #{} = Error} ->
            Details = [D || D <- maps:get(<<"details">>, Error, []), is_map(D)],
            Reasons = [R || #{<<"reason">> := R} <- Details],
            Metadata = lists:foldl(
                fun
                    (#{<<"metadata">> := M}, Acc) when is_map(M) -> maps:merge(Acc, M);
                    (_, Acc) -> Acc
                end,
                #{},
                Details
            ),
            Now = erlang:system_time(millisecond),
            Reset = first_reset([
                reset_at(maps:get(<<"quotaResetTimeStamp">>, Metadata, undefined), Now),
                duration(maps:get(<<"quotaResetDelay">>, Metadata, undefined)),
                duration(hd([D || #{<<"retryDelay">> := D} <- Details] ++ [undefined]))
            ]),
            Quota = lists:member(<<"QUOTA_EXHAUSTED">>, Reasons),
            Capacity = lists:member(<<"MODEL_CAPACITY_EXHAUSTED">>, Reasons),
            Exhausted =
                maps:get(<<"status">>, Error, <<>>) =:= <<"RESOURCE_EXHAUSTED">> orelse
                    maps:get(<<"code">>, Error, 0) =:= 429,
            Meter = meter_of(maps:get(<<"model">>, Metadata, undefined), Fallback),
            OptMeter =
                case Meter of
                    undefined -> none;
                    M -> {some, M}
                end,
            case {Capacity, Quota, Reset} of
                {true, _, _} ->
                    {error, nil};
                {_, true, undefined} ->
                    {ok, {limit, Now + ?DEFAULT_LIMIT_MS, true, OptMeter}};
                {_, true, In} ->
                    {ok, {limit, Now + In, true, OptMeter}};
                {_, _, undefined} when Exhausted ->
                    {ok, {limit, Now + ?RATE_LIMIT_MS, false, OptMeter}};
                {_, _, In} when Exhausted -> {ok, {limit, Now + In, In > ?BRIEF_MS, OptMeter}};
                _ ->
                    {error, nil}
            end;
        _ ->
            {error, nil}
    catch
        _:_ -> {error, nil}
    end.

first_reset(List) -> hd([In || In <- List, is_integer(In), In > 0] ++ [undefined]).

reset_at(Stamp, Now) when is_binary(Stamp) ->
    try
        calendar:rfc3339_to_system_time(binary_to_list(Stamp), [{unit, millisecond}]) - Now
    catch
        _:_ -> undefined
    end;
reset_at(_, _) ->
    undefined.

%% A protobuf duration as Google prints it: "3s", "1.5s", "2h3m4.5s", "500ms".
duration(Text) when is_binary(Text) ->
    case
        re:run(Text, <<"([0-9]+(?:\\.[0-9]+)?)(ms|h|m|s)">>, [
            global, {capture, all_but_first, binary}
        ])
    of
        {match, Parts} ->
            round(lists:sum([number(N) * unit(U) || [N, U] <- Parts]));
        nomatch ->
            undefined
    end;
duration(_) ->
    undefined.

number(N) ->
    try
        binary_to_float(N)
    catch
        _:_ -> binary_to_integer(N)
    end.

unit(<<"h">>) -> 3600000;
unit(<<"m">>) -> 60000;
unit(<<"s">>) -> 1000;
unit(<<"ms">>) -> 1.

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
                    Now = erlang:system_time(millisecond),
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
    {Clean, Rekeyed} = rekeyed(V, Readings, Now),
    Marked = reconcile(live_meters(maps:get(<<"limitedMeters">>, Clean, #{}), Now), Readings, Now),
    Final =
        case map_size(Marked) of
            0 -> maps:remove(<<"limitedMeters">>, Clean);
            _ -> Clean#{<<"limitedMeters">> => Marked}
        end,
    {Final, Acc orelse Rekeyed orelse Final =/= V}.

%% The legacy single-account mark named no meter, so the meters whose reset it
%% matched take it over; one that matched nothing is dropped and the account
%% re-learns its limits from the wire.
rekeyed(V, Readings, Now) ->
    case maps:find(<<"limitedUntil">>, V) of
        {ok, Until} when is_integer(Until) ->
            Matched = [Id || {Id, _, {some, ResetsAt}} <- Readings, ResetsAt =:= Until],
            Meters = maps:get(<<"limitedMeters">>, V, #{}),
            Added = lists:foldl(
                fun(Meter, AccM) -> AccM#{Meter => Until} end, live_meters(Meters, Now), Matched
            ),
            {maps:remove(<<"limitedUntil">>, V#{<<"limitedMeters">> => Added}), true};
        _ ->
            {V, false}
    end.

%% A meter the report puts at 100 percent is marked until the reset it names,
%% so the next request skips it without spending a 429. A mark whose window the
%% report has replaced — under 100 percent used, resetting sooner than the mark
%% claims — is dropped: the quota came back and the mark did not. A meter the
%% report leaves out keeps its mark, because retrieveUserQuota omits some models
%% entirely and silence is not room.
reconcile(Meters, Readings, Now) ->
    lists:foldl(fun(Reading, Acc) -> reconcile_one(Reading, Acc, Now) end, Meters, Readings).

reconcile_one({Meter, Used0, Reset0}, Acc, Now) ->
    Used = used_percent(Used0),
    Reset = resets_at(Reset0),
    case Used of
        undefined ->
            Acc;
        _ when Used >= 100 ->
            case is_integer(Reset) andalso Reset > Now of
                true -> Acc#{Meter => Reset};
                false -> Acc
            end;
        _ ->
            case {maps:find(Meter, Acc), Reset} of
                {{ok, Until}, R} when is_integer(R), R < Until -> maps:remove(Meter, Acc);
                _ -> Acc
            end
    end.

used_percent({some, Used}) when is_number(Used) -> Used;
used_percent(_) -> undefined.

resets_at({some, Reset}) when is_integer(Reset) -> Reset;
resets_at(_) -> undefined.

live_meters(Meters, Now) ->
    maps:filter(fun(_, Until) -> is_integer(Until) andalso Until > Now end, Meters).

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
