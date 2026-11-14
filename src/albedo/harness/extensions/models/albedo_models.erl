-module(albedo_models).
%% models.dev catalog cache: the bounded fetch through albedo_cached_fetch,
%% and the parsed catalog pinned once per file revision. Lookups, listing,
%% and the fetch's acceptance check are Gleam (models/catalogue.gleam).
%%
%% This stays Erlang for what no SDK helper provides: a persistent term
%% shared without copying, a per-catalog lock, the term-format index file,
%% and the file revision read from its size and mtime.

-include_lib("kernel/include/file.hrl").
-export([refresh/4, reload/3, catalog/1]).

-define(MAX_BYTES, 33554432).
-define(REFRESH_PROCESS, albedo_models_refresh).

%% Every error the shared fetch reports on this cache's behalf keeps this
%% catalog's name, so the wording stays this module's own.
-define(WHAT, <<"models catalog">>).

refresh(Catalog, Url, MaxAgeMs, Accept) ->
    albedo_cached_fetch:refresh(
        Catalog,
        Url,
        MaxAgeMs,
        ?REFRESH_PROCESS,
        ?WHAT,
        Accept,
        fun after_write/1
    ).

reload(Catalog, Url, Accept) ->
    albedo_cached_fetch:reload(Catalog, Url, ?WHAT, Accept, fun after_write/1).

%% Once a catalog is replaced, its parse index and revision cache are stale;
%% both self-heal on the next parse, but dropping them keeps the next lookup
%% from trusting the old revision first.
after_write(Catalog) ->
    _ = persistent_term:erase({?MODULE, Catalog}),
    _ = file:delete(index_path(Catalog)),
    nil.

%% {ok, {Index, Providers}} for the file's current revision, or
%% {error, Reason}.
catalog(Catalog0) ->
    case revision(unicode:characters_to_list(Catalog0)) of
        {ok, #{index := Index, providers := Providers}} -> {ok, {Index, Providers}};
        {error, _} = Error -> Error
    end.

%% Parsing 4 MiB per request would be wasteful, so a file revision is parsed once.
revision(Catalog) ->
    case file:read_file_info(Catalog, [{time, posix}]) of
        {ok, #file_info{type = regular, size = Size, mtime = Modified}} when Size =< ?MAX_BYTES ->
            Revision = {Size, Modified},
            case persistent_term:get({?MODULE, Catalog}, undefined) of
                {Revision, Index} -> {ok, Index};
                _ -> load(Catalog, Revision)
            end;
        {ok, _} ->
            {error, <<"models catalog is too large">>};
        _ ->
            {error, <<"no models catalog is cached">>}
    end.

%% persistent_term pins the cached value for the VM lifetime and each replacement
%% costs a global GC pass, so the decoded JSON is reduced to the fields lookup and
%% list read. Index entries name their provider instead of embedding it: embedded
%% provider maps are shared on the heap but expand to over a gigabyte when copied.
%%
%% Sessions start turns together, so a missing revision is parsed by one caller
%% while the rest wait on the lock and then read its result.
load(Catalog, Revision) ->
    global:trans(
        {{?MODULE, Catalog}, self()},
        fun() ->
            case persistent_term:get({?MODULE, Catalog}, undefined) of
                {Revision, Index} ->
                    {ok, Index};
                _ ->
                    case
                        albedo_cached_fetch:isolated(?WHAT, fun() ->
                            from_index(Catalog, Revision)
                        end)
                    of
                        ok -> {ok, element(2, persistent_term:get({?MODULE, Catalog}))};
                        Error -> Error
                    end
            end
        end,
        [node()]
    ).

%% The reduced index of the current revision, saved beside the catalog, loads
%% straight into its final shape; decoding the JSON takes several times more
%% memory than the index it produces. A missing or stale index is rebuilt.
from_index(Catalog, Revision) ->
    case file:read_file(index_path(Catalog)) of
        {ok, Bytes} ->
            try binary_to_term(Bytes, [safe]) of
                {3, Revision, #{index := I, providers := P} = CatalogData} when
                    is_map(I), is_map(P)
                ->
                    persistent_term:put({?MODULE, Catalog}, {Revision, CatalogData}),
                    ok;
                _ ->
                    parse(Catalog, Revision)
            catch
                _:_ -> parse(Catalog, Revision)
            end;
        _ ->
            parse(Catalog, Revision)
    end.

index_path(Catalog) -> Catalog ++ ".index".

parse(Catalog, Revision) ->
    case albedo_credentials:read_json(Catalog) of
        {ok, Decoded} ->
            case 'albedo@harness@extensions@models@catalog':prepare(Decoded) of
                {ok, {prepared, Providers, Index, Replacement}} ->
                    CatalogData = #{index => Index, providers => Providers},
                    Current = retrim(Catalog, Replacement, Revision),
                    save_index(Catalog, Current, CatalogData),
                    persistent_term:put({?MODULE, Catalog}, {Current, CatalogData}),
                    ok;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, invalid} ->
            {error, <<"models catalog is not valid JSON">>};
        _ ->
            {error, <<"models catalog could not be read">>}
    end.

%% Best effort: without an index the next start parses the catalog again.
save_index(Catalog, Revision, CatalogData) ->
    _ = albedo_credentials:write(
        index_path(Catalog),
        term_to_binary({3, Revision, CatalogData}, [{compressed, 1}])
    ),
    ok.

%% A catalog cached before trimming existed is trimmed in place on first parse,
%% keeping its mtime so the refresh schedule is unchanged. Answers the revision
%% the cache entry must carry: the rewritten file's, or the original's when the
%% file is already trimmed or cannot be replaced.
retrim(Catalog, Replacement, {_, Modified} = Revision) ->
    case Replacement of
        none ->
            Revision;
        {some, Bytes} ->
            case albedo_cached_fetch:commit(Catalog, Bytes, ?WHAT, fun after_write/1) of
                {ok, nil} ->
                    _ = file:write_file_info(Catalog, #file_info{mtime = Modified}, [{time, posix}]),
                    case file:read_file_info(Catalog, [{time, posix}]) of
                        {ok, #file_info{size = Size, mtime = Mtime}} -> {Size, Mtime};
                        _ -> Revision
                    end;
                _ ->
                    Revision
            end
    end.
