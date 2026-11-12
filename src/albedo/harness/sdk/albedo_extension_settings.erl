-module(albedo_extension_settings).
-include_lib("kernel/include/file.hrl").
-export([
    home/0,
    read/1,
    update_section/4,
    rename_key/4
]).

-define(MAX_BYTES, 1048576).

%% Typed callbacks stay in Gleam. Only the encoded owned fields cross back
%% into the document, so keys unknown to the section's decoder survive.
update_section(Home, Name, Prepare, Validate) ->
    albedo_settings_store:with_lock(Home, fun() ->
        albedo_settings_store:guarded(fun() ->
            Read = read_locked(Home),
            albedo_settings_store:check(Read),
            {ok, Bytes} = Read,
            Sections = json:decode(Bytes),
            true = is_map(Sections),
            Saved = albedo_settings_store:object(Name, Sections),
            case Prepare(Saved) of
                {error, _} = PrepareError ->
                    PrepareError;
                {ok, {Encoded, Removed}} ->
                    Fields = json:decode(Encoded),
                    true = is_map(Fields),
                    true = lists:all(fun(Key) -> not maps:is_key(Key, Fields) end, Removed),
                    Candidate = maps:merge(maps:without(Removed, Saved), Fields),
                    case Validate(Candidate) of
                        {error, _} = ValidateError ->
                            ValidateError;
                        {ok, Value} ->
                            Updated = Sections#{Name => Candidate},
                            case iolist_size(json:encode(Updated)) =< ?MAX_BYTES of
                                false ->
                                    {error, <<"extensions.json exceeds 1 MiB">>};
                                true ->
                                    ok = albedo_settings_store:commit_group(
                                        Home, #{<<"extensions.json">> => Updated}
                                    ),
                                    {ok, Value}
                            end
                    end
            end
        end)
    end).

home() ->
    unicode:characters_to_binary(
        case os:getenv("ALBEDO_HOME") of
            false ->
                case os:getenv("HOME") of
                    false -> ".albedo";
                    Home -> filename:join(Home, ".albedo")
                end;
            Home ->
                Home
        end
    ).

read(Home) ->
    albedo_settings_lock:with_lock(
        Home,
        fun() -> read_locked(Home) end,
        fun() -> {error, <<"settings store is busy">>} end
    ).

read_locked(Home) ->
    Path = filename:join(Home, <<"extensions.json">>),
    case file:read_file_info(Path) of
        {error, enoent} ->
            {ok, <<"{}">>};
        {ok, #file_info{type = regular, size = Size}} when Size =< ?MAX_BYTES ->
            case file:read_file(Path) of
                {ok, Bytes} when byte_size(Bytes) =< ?MAX_BYTES -> {ok, Bytes};
                {ok, _} -> {error, <<"extensions.json exceeds 1 MiB">>};
                _ -> {error, <<"could not read extensions.json">>}
            end;
        {ok, #file_info{type = regular}} ->
            {error, <<"extensions.json exceeds 1 MiB">>};
        _ ->
            {error, <<"extensions.json is not a readable regular file">>}
    end.

%% Moves `Old` to `New` in the top-level object (`root`) or in one section
%% (`{section, Name}`), when `Old` is there and `New` is not, so a renamed
%% extension keeps its settings and its global default. Answers whether it
%% moved.
rename_key(Home, {named_section, Name}, Old, New) ->
    rename_key(Home, {section, Name}, Old, New);
rename_key(Home, Scope, Old, New) ->
    albedo_settings_lock:with_lock(
        Home,
        fun() ->
            try
                {ok, Bytes} = read_locked(Home),
                Sections =
                    case Bytes of
                        <<>> -> #{};
                        _ -> json:decode(Bytes)
                    end,
                true = is_map(Sections),
                Entries =
                    case Scope of
                        root ->
                            Sections;
                        {section, Name} ->
                            case maps:get(Name, Sections, #{}) of
                                Map when is_map(Map) -> Map;
                                _ -> #{}
                            end
                    end,
                case {maps:find(Old, Entries), maps:is_key(New, Entries)} of
                    {{ok, Value}, false} ->
                        Moved = maps:put(New, Value, maps:remove(Old, Entries)),
                        Updated =
                            case Scope of
                                root -> Moved;
                                {section, Section} -> Sections#{Section => Moved}
                            end,
                        case
                            albedo_credentials:write(
                                filename:join(Home, <<"extensions.json">>), Updated
                            )
                        of
                            ok -> {ok, true};
                            _ -> {error, <<"could not save extensions.json">>}
                        end;
                    _ ->
                        {ok, false}
                end
            catch
                _:_ -> {error, <<"extensions.json is not a valid settings object">>}
            end
        end,
        fun() -> {error, <<"settings store is busy">>} end
    ).
