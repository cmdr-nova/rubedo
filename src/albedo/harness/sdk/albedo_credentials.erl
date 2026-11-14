-module(albedo_credentials).
%% creds.json, the one file holding every secret albedo keeps, and the storage
%% helpers around it: atomic 0600 writes and account credential helpers.
%% Mutations use the shared per-home settings lock. Sections:
%% "accounts" holds OAuth accounts and keys by provider store key, one object
%% or a list; "providers" holds a profile's apiKey by profile name; "mcp" holds
%% an MCP server's bearerToken, headers and env by server name.

-include_lib("kernel/include/file.hrl").

-export([
    stored_accounts/2,
    stored_candidates/5,
    stored_value/1,
    stored_bound/3,
    stored_order/5,
    stored_selected/1,
    stored_until/2,
    stored_public_id/1,
    stored_renew/3,
    stored_reread/2,
    stored_mark/3,
    stored_expire/1,
    read/1,
    read_json/1, read_json/2,
    write/2, write/3,
    creds_path/1,
    accounts/1,
    put_accounts/2,
    mcp/1,
    config/1,
    profile/2,
    migrate/2,
    migrated/0,
    values/2,
    bound_values/3,
    oauth/2,
    put_values/3,
    stale/2
]).

creds_path(Home) ->
    filename:join(unicode:characters_to_list(Home), "creds.json").

%% The raw locator never crosses the typed credential SDK's public boundary.
stored_accounts(Home, Store) ->
    credential_result(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                case accounts(creds_path(Home)) of
                    {ok, Data} -> {ok, [{stored, Home, Store, V} || V <- values(Data, Store)]};
                    {error, enoent} -> {ok, []};
                    _ -> {error, <<"Stored credentials are unreadable">>}
                end
            end,
            fun credential_busy/0
        )
    ).

stored_candidates(Home, Store, Profile, Endpoint, Lookups) ->
    credential_result(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                case profile(Home, Profile) of
                    {ok, #{<<"apiKey">> := <<_, _/binary>> = Key}} ->
                        Id = 'albedo@harness@sdk@rotation':key_label(Key),
                        {ok, [
                            {inline, Home, Store, Profile, #{
                                <<"type">> => <<"key">>,
                                <<"apiKey">> => Key,
                                <<"endpoint">> => Endpoint,
                                <<"label">> => Profile,
                                <<"_albedo_account_id">> => Id,
                                <<"limitedUntil">> => 'albedo@harness@sdk@accounts':noted(Store, Id)
                            }}
                        ]};
                    {ok, _} ->
                        case stored_accounts(Home, Store) of
                            {ok, Saved} ->
                                Env = [
                                    {environment, Home, Store, V}
                                 || V <- 'albedo@harness@sdk@key_accounts':environment_values(Home, Store, Endpoint, Lookups)
                                ],
                                {ok, Saved ++ Env};
                            Error ->
                                Error
                        end;
                    Error ->
                        Error
                end
            end,
            fun credential_busy/0
        )
    ).

stored_value({inline, _, _, _, Value}) -> Value;
stored_value({_, _, _, Value}) -> Value.
stored_selected(Account) -> maps:get(<<"selected">>, stored_value(Account), false) =:= true.
stored_public_id(Account) ->
    case maps:get(<<"_albedo_account_id">>, stored_value(Account), <<>>) of
        Id when is_binary(Id) -> Id;
        _ -> <<>>
    end.
stored_until(Account, Meter) -> 'albedo@harness@sdk@accounts':until_of(stored_value(Account), Meter).

stored_bound(Home, Profile, Stored) ->
    credential_result(
        case bound_values(Home, Profile, [stored_value(V) || V <- Stored]) of
            {ok, Bound} -> {ok, [hd([S || S <- Stored, stored_value(S) =:= V]) || V <- Bound]};
            Error -> Error
        end
    ).

stored_order(Scope, Pairs, Session, Identity, Meter) ->
    Indexed = [{stored_value(S), {S, V}} || {S, V} <- Pairs],
    Ordered = 'albedo@harness@sdk@accounts':arrange(
        Scope,
        [Raw || {Raw, _} <- Indexed],
        Session,
        fun(Raw) ->
            {_, {_, Value}} = lists:keyfind(Raw, 1, Indexed),
            Identity(Value)
        end,
        fun(Raw) -> Raw end,
        Meter
    ),
    [
        begin
            {_, Pair} = lists:keyfind(Raw, 1, Indexed),
            Pair
        end
     || Raw <- Ordered
    ].

credential_busy() -> {error, <<"credential store is busy">>}.
credential_result({error, Error}) when not is_binary(Error) ->
    {error, <<"Credential store is unavailable">>};
credential_result(Result) ->
    Result.

%% Read-only busy fallback. This does not acquire the lock again.
stored_reread({stored, Home, Store, _} = Snapshot, Identity) ->
    credential_result(
        case accounts(creds_path(Home)) of
            {ok, Data} ->
                case locate(Snapshot, values(Data, Store), Identity) of
                    {ok, Current} -> {ok, {stored, Home, Store, Current}};
                    Error -> Error
                end;
            _ ->
                {error, <<"Stored credentials are unreadable">>}
        end
    ).

locate(Snapshot, Values, Identity) ->
    Original = stored_value(Snapshot),
    Expected = Identity(Original),
    Id = stored_public_id(Snapshot),
    Matches = [
        V
     || V <- Values,
        (Id =:= <<>> orelse maps:get(<<"_albedo_account_id">>, V, <<>>) =:= Id),
        Identity(V) =:= Expected
    ],
    case {Expected, Matches} of
        {{ok, _}, [Current | _]} -> {ok, Current};
        _ -> {error, <<"credential changed during refresh">>}
    end.

stored_renew({stored, Home, Store, _} = Snapshot, Identity, Update) ->
    credential_result(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                case stored_reread(Snapshot, Identity) of
                    {ok, {stored, _, _, Current}} ->
                        case Update(Current) of
                            {ok, Encoded} ->
                                case decode_patch(Encoded) of
                                    {ok, Patch} ->
                                        Updated = maps:merge(Current, Patch),
                                        SameId =
                                            maps:get(<<"_albedo_account_id">>, Current, undefined) =:=
                                                maps:get(
                                                    <<"_albedo_account_id">>, Updated, undefined
                                                ),
                                        case {SameId, Identity(Updated)} of
                                            {true, {ok, _}} ->
                                                case
                                                    replace_current(Home, Store, Current, Updated)
                                                of
                                                    {ok, nil} ->
                                                        {ok, {stored, Home, Store, Updated}};
                                                    Error ->
                                                        Error
                                                end;
                                            _ ->
                                                {error, <<"Credential patch is invalid">>}
                                        end;
                                    Error ->
                                        Error
                                end;
                            Error ->
                                Error
                        end;
                    Error ->
                        Error
                end
            end,
            fun credential_busy/0
        )
    ).

decode_patch(Encoded) ->
    try json:decode(Encoded) of
        Patch when is_map(Patch) -> {ok, Patch};
        _ -> {error, <<"Credential patch is invalid">>}
    catch
        _:_ -> {error, <<"Credential patch is invalid">>}
    end.

%% Reread after the callback as it may call another operation reentrantly.
%% Never recreate a row removed or replaced during that operation.
replace_current(Home, Store, Current, Updated) ->
    Path = creds_path(Home),
    case accounts(Path) of
        {ok, Data} ->
            Original = maps:get(Store, Data, []),
            All =
                case is_list(Original) of
                    true -> Original;
                    false -> [Original]
                end,
            case lists:member(Current, All) of
                false ->
                    {error, <<"Account is unavailable or changed">>};
                true when Current =:= Updated -> {ok, nil};
                true ->
                    Replaced = [
                        case V =:= Current of
                            true -> Updated;
                            false -> V
                        end
                     || V <- All
                    ],
                    Kept =
                        case is_list(Original) of
                            true -> Replaced;
                            false -> hd(Replaced)
                        end,
                    case put_accounts(Path, Data#{Store => Kept}) of
                        ok -> {ok, nil};
                        _ -> {error, <<"could not persist refreshed credential">>}
                    end
            end;
        _ ->
            {error, <<"Stored credentials are unreadable">>}
    end.

%% Metadata may change after selection, but identity and consumed material may
%% not. This guard does not accept a newly refreshed token for an old attempt.
same_material(Original, Current) ->
    Fields = [
        <<"_albedo_account_id">>,
        <<"type">>,
        <<"accountId">>,
        <<"accountUserId">>,
        <<"email">>,
        <<"access">>,
        <<"refresh">>,
        <<"apiKey">>,
        <<"token">>,
        <<"endpoint">>,
        <<"projectId">>,
        <<"orgId">>,
        <<"server">>,
        <<"endpointsApi">>
    ],
    maps:with(Fields, Original) =:= maps:with(Fields, Current).

stored_mark({environment, _, Store, Original}, Until, _) ->
    case maps:get(<<"_albedo_account_id">>, Original, <<>>) of
        <<"env:", Variable/binary>> ->
            case os:getenv(binary_to_list(Variable)) of
                Value when is_list(Value) ->
                    note_exact(Store, Original, unicode:characters_to_binary(Value), Until);
                _ ->
                    {error, <<"Account is unavailable or changed">>}
            end;
        _ ->
            {error, <<"Account is unavailable or changed">>}
    end;
stored_mark({inline, Home, Store, Profile, Original}, Until, _) ->
    credential_result(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                case profile(Home, Profile) of
                    {ok, Current} ->
                        note_exact(Store, Original, maps:get(<<"apiKey">>, Current, <<>>), Until);
                    Error ->
                        Error
                end
            end,
            fun credential_busy/0
        )
    );
stored_mark({stored, Home, Store, Original}, Until, Meter) ->
    credential_result(
        case
            'albedo@harness@sdk@accounts':mark_exact(
                creds_path(Home),
                Store,
                fun(Current) -> same_material(Original, Current) end,
                Until,
                Meter
            )
        of
            {ok, _} -> {ok, nil};
            Error -> Error
        end
    ).

note_exact(Store, Original, Current, Until) ->
    case Current =:= maps:get(<<"apiKey">>, Original, undefined) of
        true ->
            'albedo@harness@sdk@accounts':note(Store, maps:get(<<"_albedo_account_id">>, Original), Until),
            {ok, nil};
        false ->
            {error, <<"Account is unavailable or changed">>}
    end.

stored_expire({stored, Home, Store, Original}) ->
    credential_result(
        albedo_settings_lock:with_lock(
            Home,
            fun() ->
                case accounts(creds_path(Home)) of
                    {ok, Data} ->
                        case [V || V <- values(Data, Store), same_material(Original, V)] of
                            [Current | _] ->
                                replace_current(Home, Store, Current, Current#{<<"expires">> => 0});
                            [] ->
                                {error, <<"Account is unavailable or changed">>}
                        end;
                    _ ->
                        {error, <<"Stored credentials are unreadable">>}
                end
            end,
            fun credential_busy/0
        )
    );
stored_expire(_) ->
    {ok, nil}.

%% The accounts by store key. A creds.json not yet written reads as enoent.
accounts(Path) -> section(Path, <<"accounts">>).

%% Replaces the accounts; the caller holds the lock.
put_accounts(Path, Accounts) -> put_section(Path, <<"accounts">>, Accounts).

%% Every profile's saved apiKey, by profile name.
provider_keys(Home) ->
    case section(creds_path(Home), <<"providers">>) of
        {ok, Profiles} -> keys(Profiles);
        _ -> #{}
    end.

keys(Profiles) ->
    maps:from_list([
        {Name, Key}
     || {Name, #{<<"apiKey">> := <<_, _/binary>> = Key}} <-
            maps:to_list(Profiles)
    ]).

%% Every MCP server's secrets, by server name.
mcp(Home) ->
    case section(creds_path(Home), <<"mcp">>) of
        {ok, Servers} -> {ok, maps:filter(fun(_, Secret) -> is_map(Secret) end, Servers)};
        {error, enoent} -> {ok, #{}};
        Error -> Error
    end.

%% config.json with each profile's saved apiKey filled in. A key still written
%% in config.json is a hand edit newer than the saved one, so it wins until the
%% next boot moves it.
config(Home) ->
    albedo_settings_lock:with_lock(
        Home,
        fun() -> config_locked(Home) end,
        fun() -> {error, busy} end
    ).

%% Typed consumers decode the snapshot; legacy flat configs have no named profile.
profile(Home, Name) ->
    case config(Home) of
        {ok, #{<<"providers">> := Profiles}} when is_map(Profiles) ->
            {ok, maps:get(Name, Profiles, #{})};
        {ok, _} ->
            {ok, #{}};
        _ ->
            {error, <<"Provider profile is unavailable">>}
    end.

config_locked(Home) ->
    case read(config_path(Home)) of
        {ok, #{<<"providers">> := Profiles} = Config} when is_map(Profiles) ->
            Keys = provider_keys(Home),
            {ok, Config#{
                <<"providers">> := maps:map(
                    fun(Name, Profile) ->
                        with_key(Profile, maps:get(Name, Keys, <<>>))
                    end,
                    Profiles
                )
            }};
        {ok, Flat} ->
            {ok, with_key(Flat, maps:get(<<"default">>, provider_keys(Home), <<>>))};
        Error ->
            Error
    end.

with_key(#{<<"apiKey">> := <<_, _/binary>>} = Profile, _) -> Profile;
with_key(Profile, <<>>) -> Profile;
with_key(Profile, Key) when is_map(Profile) -> Profile#{<<"apiKey">> => Key};
with_key(Profile, _) -> Profile.

config_path(Home) ->
    filename:join(unicode:characters_to_list(Home), "config.json").

section(Path, Name) ->
    case read(Path) of
        {ok, Document} ->
            case maps:get(Name, Document, #{}) of
                Section when is_map(Section) -> {ok, Section};
                _ -> {error, invalid}
            end;
        Error ->
            Error
    end.

%% Rewrites one section, keeping the others as they stand; an empty section
%% is dropped. An unreadable file is left alone rather than replaced.
put_section(Path, Name, Section) ->
    Current =
        case read(Path) of
            {ok, Document} -> {ok, Document};
            {error, enoent} -> {ok, #{}};
            Error -> Error
        end,
    case Current of
        {ok, Found} when map_size(Section) =:= 0 -> write(Path, maps:remove(Name, Found));
        {ok, Found} -> write(Path, Found#{Name => Section});
        {error, _} -> {error, invalid}
    end.

%% Moves every secret still kept elsewhere into creds.json: auth.json's
%% accounts, mcp-credentials.json's servers, and each config.json profile's
%% apiKey. creds.json is written before anything is removed, and the old files
%% go to backups/ with Stamp in their names, so an interrupted run loses
%% nothing and the next boot finishes it. Returns the files it moved from.
migrate(Home, Stamp0) ->
    Stamp = unicode:characters_to_list(Stamp0),
    Path = creds_path(Home),
    albedo_settings_lock:with_lock(
        filename:dirname(Path),
        fun() ->
            Result =
                case read(Path) of
                    {error, enoent} -> migrate(Home, Stamp, #{});
                    {ok, Document} -> migrate(Home, Stamp, Document);
                    {error, _} -> {error, <<"creds.json is unreadable; repair it first">>}
                end,
            case Result of
                {ok, Moved} ->
                    case albedo_account_migration:run(Home) of
                        {ok, nil} -> {ok, Moved};
                        Error -> Error
                    end;
                Error ->
                    Error
            end
        end,
        fun() -> {error, <<"credential store is busy">>} end
    ).

migrate(Home, Stamp, Document) ->
    Dir = unicode:characters_to_list(Home),
    Legacy = [
        {File, Section, Found}
     || {Name, Section} <- [
            {"auth.json", <<"accounts">>},
            {"mcp-credentials.json", <<"mcp">>}
        ],
        File <- [filename:join(Dir, Name)],
        {ok, Found} <- [read(File)]
    ],
    Config =
        case read(config_path(Home)) of
            {ok, Found} -> Found;
            _ -> #{}
        end,
    Keys = config_keys(Config),
    case Legacy =:= [] andalso map_size(Keys) =:= 0 of
        true ->
            {ok, []};
        false ->
            Sections =
                [{Section, legacy_section(Section, Found)} || {_, Section, Found} <- Legacy] ++
                    [{<<"providers">>, maps:map(fun(_, Key) -> #{<<"apiKey">> => Key} end, Keys)}],
            case write(creds_path(Home), lists:foldl(fun merge_section/2, Document, Sections)) of
                ok -> retire(Home, Stamp, [File || {File, _, _} <- Legacy], Config, Keys);
                {error, _} -> {error, <<"could not write creds.json">>}
            end
    end.

legacy_section(<<"mcp">>, Found) -> maps:get(<<"servers">>, Found, #{});
legacy_section(_, Found) -> Found.

%% What the old file held wins over creds.json: it can only be newer.
merge_section({Name, Found}, Document) when map_size(Found) > 0 ->
    Current =
        case maps:get(Name, Document, #{}) of
            Section when is_map(Section) -> Section;
            _ -> #{}
        end,
    Document#{Name => maps:merge(Current, Found)};
merge_section(_, Document) ->
    Document.

%% Startup owns the home and holds its mutation lock while moving secrets.
retire(Home, Stamp, Files, Config, Keys) ->
    _ = filelib:ensure_path(filename:join(unicode:characters_to_list(Home), "backups")),
    Backup = fun(File) -> backup(Home, filename:basename(File), Stamp) end,
    Moved = [
        unicode:characters_to_binary(filename:basename(File))
     || File <- Files, move(File, Backup(File))
    ],
    Stripped = map_size(Keys) > 0 andalso strip_keys(Home, Config, Backup("config.json")),
    Retired = Moved ++ [<<"config.json">> || Stripped],
    persistent_term:put({?MODULE, migrated}, Retired),
    {ok, Retired}.

%% Each client can observe this daemon's migration. Dismissal is a saved UI
%% preference and does not destroy the native observation for other clients.
migrated() -> persistent_term:get({?MODULE, migrated}, []).

move(File, To) ->
    case file:rename(File, To) of
        ok -> seal(To);
        {error, _} -> false
    end.

%% Clears every mode bit on a backup: even its owner must chmod it before
%% reading, so tools and agents running as the user never read the secrets by
%% accident. Deleting it needs only the folder, so rm -f still works.
seal(Backup) ->
    _ = file:change_mode(Backup, 0),
    true.

%% Where a migration keeps File's old copy: backups/<File>-before-creds-<Stamp>.
backup(Home, File, Stamp) ->
    filename:join([unicode:characters_to_list(Home), "backups", File ++ "-before-creds-" ++ Stamp]).

strip_keys(Home, Config, Backup) ->
    case file:copy(config_path(Home), Backup) of
        {ok, _} -> seal(Backup) andalso write(config_path(Home), without_keys(Config)) =:= ok;
        {error, _} -> false
    end.

config_keys(#{<<"providers">> := Profiles}) when is_map(Profiles) -> keys(Profiles);
config_keys(#{<<"apiKey">> := <<_, _/binary>> = Key}) -> #{<<"default">> => Key};
config_keys(_) -> #{}.

without_keys(#{<<"providers">> := Profiles} = Config) when is_map(Profiles) ->
    Config#{
        <<"providers">> := maps:map(
            fun
                (_, Profile) when is_map(Profile) ->
                    maps:remove(<<"apiKey">>, Profile);
                (_, Profile) ->
                    Profile
            end,
            Profiles
        )
    };
without_keys(Config) ->
    maps:remove(<<"apiKey">>, Config).

read(Path) ->
    case read_json(Path) of
        {ok, Data} when is_map(Data) -> {ok, Data};
        {ok, _} -> {error, invalid};
        Error -> Error
    end.

read_json(Path) ->
    case
        lists:member(
            unicode:characters_to_binary(filename:basename(Path)),
            [
                <<"config.json">>,
                <<"creds.json">>,
                <<"extensions.json">>,
                <<"capabilities.json">>,
                <<"picker.json">>
            ]
        )
    of
        true ->
            albedo_settings_lock:with_lock(
                filename:dirname(Path),
                fun() -> read_json_locked(Path) end,
                fun() -> {error, busy} end
            );
        false ->
            read_json_locked(Path)
    end.

read_json_locked(Path) ->
    case file:read_file(Path) of
        {ok, Bytes} ->
            try json:decode(Bytes) of
                Term -> {ok, Term}
            catch
                _:_ -> {error, invalid}
            end;
        Error ->
            Error
    end.

read_json(Path, Default) ->
    case read_json(Path) of
        {ok, Term} -> Term;
        _ -> Default
    end.

write(Path, Data) ->
    write(Path, Data, [sync, {mode, 8#600}]).

write(Path, Data, Options) ->
    PathList = unicode:characters_to_list(Path),
    Temporary = PathList ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive])),
    _ = filelib:ensure_dir(PathList),
    Bytes =
        case Data of
            B when is_binary(B) -> B;
            L when is_list(L) -> iolist_to_binary(L);
            _ -> iolist_to_binary(json:encode(Data))
        end,
    case file:open(Temporary, [write, binary, exclusive]) of
        {ok, Device} ->
            try
                Sealed =
                    case proplists:get_value(mode, Options) of
                        undefined -> ok;
                        Mode -> file:change_mode(Temporary, Mode)
                    end,
                case Sealed of
                    ok ->
                        case file:write(Device, Bytes) of
                            ok ->
                                Synced =
                                    case lists:member(sync, Options) of
                                        true -> file:sync(Device);
                                        false -> ok
                                    end,
                                case Synced of
                                    ok -> file:rename(Temporary, PathList);
                                    Error -> Error
                                end;
                            Error ->
                                Error
                        end;
                    Error ->
                        Error
                end
            after
                file:close(Device),
                file:delete(Temporary)
            end;
        Error ->
            Error
    end.

stale(Path, MaxAgeMs) -> not fresh(Path, MaxAgeMs).

fresh(Path, MaxAgeMs) ->
    case file:read_file_info(Path, [{time, posix}]) of
        {ok, #file_info{type = regular, mtime = Modified}} ->
            erlang:system_time(millisecond) - Modified * 1000 < MaxAgeMs;
        _ ->
            false
    end.

values(Data, Key) ->
    case maps:get(Key, Data, []) of
        List when is_list(List) -> [V || V <- List, is_map(V)];
        One when is_map(One) -> [One];
        _ -> []
    end.

oauth(Data, Key) ->
    [V || V <- values(Data, Key), maps:get(<<"type">>, V, <<>>) =:= <<"oauth">>].

put_values(Data, Key, []) -> maps:remove(Key, Data);
put_values(Data, Key, [One]) -> Data#{Key => One};
put_values(Data, Key, Many) -> Data#{Key => Many}.

%% A profile's explicit public account identity confines this transport to that
%% account. No matching credential is an error rather than a silent fallback.
bound_values(_, <<>>, Values) ->
    {ok, Values};
bound_values(Home, Profile, Values) ->
    albedo_settings_lock:with_lock(
        Home,
        fun() ->
            case config_locked(Home) of
                {ok, Config} ->
                    Saved =
                        case maps:find(<<"providers">>, Config) of
                            {ok, Profiles} -> maps:get(Profile, Profiles, #{});
                            error when Profile =:= <<"default">> -> Config;
                            error -> #{}
                        end,
                    case
                        {
                            maps:get(<<"accountId">>, Saved, null),
                            maps:get(<<"accountIds">>, Saved, null)
                        }
                    of
                        {null, Ids} when is_list(Ids), Ids =/= [] ->
                            Selected = [
                                V
                             || Id <- Ids,
                                V <- Values,
                                maps:get(<<"_albedo_account_id">>, V, null) =:= Id
                            ],
                            Missing = [
                                Id
                             || Id <- Ids,
                                not lists:any(
                                    fun(V) ->
                                        maps:get(<<"_albedo_account_id">>, V, null) =:= Id
                                    end,
                                    Selected
                                )
                            ],
                            case {Selected, Missing} of
                                {[], [Id | _]} ->
                                    unavailable_account(Id);
                                {_, []} ->
                                    {ok, Selected};
                                _ ->
                                    case
                                        lists:all(
                                            fun(Id) ->
                                                case Id of
                                                    <<"env:", _/binary>> -> true;
                                                    _ -> false
                                                end
                                            end,
                                            Missing
                                        )
                                    of
                                        true ->
                                            {ok, Selected};
                                        false ->
                                            {error,
                                                <<"Profile's selected accounts are unavailable; run /login">>}
                                    end
                            end;
                        {null, null} ->
                            case [V || V <- Values, maps:get(<<"selected">>, V, false) =:= true] of
                                [Selected | _] ->
                                    {ok, [Selected]};
                                [] ->
                                    case Values of
                                        [First | _] -> {ok, [First]};
                                        [] -> {ok, []}
                                    end
                            end;
                        {Id, null} when is_binary(Id), byte_size(Id) > 0 ->
                            case
                                [
                                    V
                                 || V <- Values, maps:get(<<"_albedo_account_id">>, V, null) =:= Id
                                ]
                            of
                                [] -> unavailable_account(Id);
                                Selected -> {ok, Selected}
                            end;
                        {_, _} ->
                            {error, <<"Profile's selected account is invalid">>}
                    end;
                _ ->
                    {error, <<"Provider profile is unavailable">>}
            end
        end,
        fun() -> {error, <<"Credential store is busy">>} end
    ).

unavailable_account(<<"env:", Var/binary>>) ->
    {error, <<Var/binary, " is not set in the daemon's environment">>};
unavailable_account(_) ->
    {error, <<"Profile's selected account is unavailable; run /login">>}.
