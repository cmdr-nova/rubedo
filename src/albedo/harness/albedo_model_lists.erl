-module(albedo_model_lists).
%% The model ids each provider catalog fetches, saved per owner and key in
%% $ALBEDO_HOME/model-lists. A saved list answers at once, also after a
%% restart, and is refetched behind the caller once older than LISTED_TTL. A
%% list never fetched before is waited on for at most FIRST_WAIT; its fetch
%% goes on and saves the answer when it lands. One fetch runs per entry, and
%% a failed one keeps the saved list. Every period here is divided by
%% ALBEDO_TEST_TIME_SCALE (albedo_clock).

-export([ids/4, refetch/3, saved/2, ready/2, first_wait/0]).

-define(TABLE, albedo_model_lists).
-define(DIR, "model-lists").
-define(LISTED_TTL_MS, 300000).
%% A slow failure is not asked again for a minute; a fast one (no sign-in yet)
%% only briefly, so a sign-in shows its list on the next listing.
-define(FAILED_TTL_MS, 60000).
-define(FAST_FAILURE_MS, 1000).
-define(FAST_FAILED_TTL_MS, 2000).
-define(FIRST_WAIT_MS, 8000).
%% A fetch still running after this is stopped and counts as failed.
-define(FETCH_LIMIT_MS, 55000).
%% A list in use is refetched every few minutes; one untouched this long
%% belongs to a key or endpoint no longer listed, and a save removes it.
-define(UNUSED_MS, 30 * 86400000).

%% The ids to show: the saved list, the first fetch's answer, or Fallback
%% while neither exists.
ids(Owner, Key, Fetch, Fallback) ->
    Entry = entry(Owner, Key),
    Saved = saved_entry(Entry),
    case {fresh(Entry), Saved} of
        {{ok, {ok, Ids}}, _} ->
            Ids;
        {{ok, _}, {ok, Ids}} ->
            Ids;
        {{ok, _}, none} ->
            Fallback;
        {none, {ok, Ids}} ->
            fetcher(Entry, Owner, Fetch),
            Ids;
        {none, none} ->
            first(Entry, fetcher(Entry, Owner, Fetch), Fallback)
    end.

%% Fetches now and waits for the answer, which is saved like any other.
refetch(Owner, Key, Fetch) ->
    Entry = entry(Owner, Key),
    albedo_registry:forget(?TABLE, Entry),
    Monitor = monitor(process, fetcher(Entry, Owner, Fetch)),
    receive
        {'DOWN', Monitor, process, _, _} -> ok
    after ?FETCH_LIMIT_MS + 1000 -> demonitor(Monitor, [flush])
    end,
    case fresh(Entry) of
        {ok, Result} -> Result;
        none -> {error, <<"the model list fetch did not finish">>}
    end.

%% The list last fetched for this owner and key, without reaching the network.
saved(Owner, Key) ->
    case saved_entry(entry(Owner, Key)) of
        {ok, Ids} -> {ok, Ids};
        none -> {error, nil}
    end.

%% Whether ids/4 for this owner and key answers without waiting on a first
%% fetch: a list was saved, or a recent answer (a failure included) is known.
ready(Owner, Key) ->
    Entry = entry(Owner, Key),
    fresh(Entry) =/= none orelse saved_entry(Entry) =/= none.

%% How long ids/4 waits on a list never fetched, in scaled milliseconds.
first_wait() -> albedo_clock:delay(?FIRST_WAIT_MS).

first(Entry, Fetcher, Fallback) ->
    Monitor = monitor(process, Fetcher),
    receive
        {'DOWN', Monitor, process, Fetcher, _} ->
            case fresh(Entry) of
                {ok, {ok, Ids}} -> Ids;
                _ -> Fallback
            end
    after first_wait() ->
        demonitor(Monitor, [flush]),
        % Later callers answer from Fallback too instead of each waiting.
        remember(Entry, ?FAILED_TTL_MS, {error, <<"still fetching">>}),
        Fallback
    end.

entry(Owner, Key) ->
    binary:encode_hex(crypto:hash(sha256, [Owner, 0, Key]), lowercase).

fresh(Entry) ->
    Now = erlang:monotonic_time(millisecond),
    case albedo_registry:lookup(?TABLE, Entry) of
        {ok, {fresh, Until, Result}} when Until > Now -> {ok, Result};
        _ -> none
    end.

%% Ttl is unscaled; remember_for takes milliseconds already scaled.
remember(Entry, Ttl, Result) ->
    remember_for(Entry, albedo_clock:delay(Ttl), Result).

remember_for(Entry, Milliseconds, Result) ->
    Now = erlang:monotonic_time(millisecond),
    albedo_registry:register(?TABLE, Entry, {fresh, Now + Milliseconds, Result}),
    ets:select_delete(?TABLE, [{{'_', {fresh, '$1', '_'}}, [{'=<', '$1', Now}], [true]}]).

%% The saved list, read from disk once and then from memory. The first read
%% after a restart also restores how fresh the list is.
saved_entry(Entry) ->
    case albedo_registry:lookup(?TABLE, {saved, Entry}) of
        {ok, Saved} ->
            Saved;
        undefined ->
            Saved =
                case albedo_credentials:read_json(path(Entry)) of
                    {ok, #{<<"ids">> := Ids, <<"fetched">> := Fetched}} when
                        is_list(Ids), is_integer(Fetched)
                    ->
                        Listed = [Id || Id <- Ids, is_binary(Id)],
                        Left =
                            albedo_clock:delay(?LISTED_TTL_MS) -
                                (erlang:system_time(millisecond) - Fetched),
                        case fresh(Entry) of
                            none when Left > 0 -> remember_for(Entry, Left, {ok, Listed});
                            _ -> ok
                        end,
                        {ok, Listed};
                    _ ->
                        none
                end,
            albedo_registry:register(?TABLE, {saved, Entry}, Saved),
            Saved
    end.

save(Entry, Owner, Ids) ->
    _ = albedo_credentials:write(
        path(Entry),
        json:encode(#{
            <<"owner">> => Owner,
            <<"fetched">> => erlang:system_time(millisecond),
            <<"ids">> => Ids
        })
    ),
    albedo_registry:register(?TABLE, {saved, Entry}, {ok, Ids}),
    Dir = unicode:characters_to_list(filename:dirname(path(Entry))),
    _ = [
        file:delete(File)
     || File <- filelib:wildcard(filename:join(Dir, "*.json")),
        albedo_credentials:stale(File, ?UNUSED_MS)
    ],
    ok.

path(Entry) ->
    filename:join([albedo_extension_settings:home(), ?DIR, <<Entry/binary, ".json">>]).

%% The process fetching this entry: the one already fetching, or a new one that
%% records the answer, clears its claim and exits.
fetcher(Entry, Owner, Fetch) ->
    Claim = {asking, Entry},
    albedo_registry:register(?TABLE, table_ready, true),
    case ets:lookup(?TABLE, Claim) of
        [{_, Asking}] ->
            case is_process_alive(Asking) of
                true ->
                    Asking;
                false ->
                    ets:delete_object(?TABLE, {Claim, Asking}),
                    fetcher(Entry, Owner, Fetch)
            end;
        [] ->
            start_fetcher(Claim, Entry, Owner, Fetch)
    end.

start_fetcher(Claim, Entry, Owner, Fetch) ->
    Parent = self(),
    Fetcher = spawn(fun() ->
        receive
            {Parent, go} -> ok
        end,
        try
            Started = erlang:monotonic_time(millisecond),
            Result = bounded(Fetch),
            Ttl =
                case erlang:monotonic_time(millisecond) - Started of
                    Took when Took < ?FAST_FAILURE_MS -> ?FAST_FAILED_TTL_MS;
                    _ -> ?FAILED_TTL_MS
                end,
            case Result of
                {ok, Ids} = Listed when is_list(Ids) ->
                    save(Entry, Owner, Ids),
                    remember(Entry, ?LISTED_TTL_MS, Listed);
                {error, _} = Failed ->
                    remember(Entry, Ttl, Failed);
                _ ->
                    remember(Entry, Ttl, {error, <<"the model list fetch failed">>})
            end
        after
            ets:delete(?TABLE, Claim)
        end
    end),
    case ets:insert_new(?TABLE, {Claim, Fetcher}) of
        true ->
            Fetcher ! {Parent, go},
            Fetcher;
        false ->
            exit(Fetcher, kill),
            fetcher(Entry, Owner, Fetch)
    end.

bounded(Fetch) ->
    {Worker, Monitor} = spawn_monitor(fun() -> exit({fetched, Fetch()}) end),
    receive
        {'DOWN', Monitor, process, Worker, {fetched, Result}} -> Result;
        {'DOWN', Monitor, process, Worker, _} -> crashed
    after ?FETCH_LIMIT_MS ->
        exit(Worker, kill),
        {error, <<"the model list fetch timed out">>}
    end.
