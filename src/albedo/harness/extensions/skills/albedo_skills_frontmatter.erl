-module(albedo_skills_frontmatter).
%% The bounded frontmatter read, YAML decoding, and metadata rules for one
%% resolved SKILL.md. Discovery, links, and selection stay in albedo_skills.
-export([read/2]).

-define(MAX_FRONTMATTER_BYTES, 65536).

%% A skill that omits `name` (many installed ones do, against the specification)
%% takes `Default`, the name of the directory it was found under.
read(Path, Default) ->
    case read_frontmatter(Path) of
        {ok, undefined, Description} -> default_name(Default, Description);
        Metadata -> Metadata
    end.

default_name(Default, Description) ->
    try unicode:characters_to_binary(Default) of
        Name ->
            case valid_name(Name) of
                true -> {ok, Name, Description};
                false -> {error, "directory name is not a valid skill name"}
            end
    catch
        _:_ -> {error, "directory name is not a valid skill name"}
    end.

read_frontmatter(Path) ->
    case file:open(Path, [read, binary, raw]) of
        {ok, Io} ->
            Read = file:pread(Io, 0, ?MAX_FRONTMATTER_BYTES + 1),
            ok = file:close(Io),
            case Read of
                {ok, Data} -> extract_frontmatter(Data);
                eof -> {error, "empty SKILL.md"};
                {error, _} -> {error, "SKILL.md cannot be read"}
            end;
        {error, _} ->
            {error, "SKILL.md cannot be read"}
    end.

extract_frontmatter(Data) ->
    Lines = binary:split(Data, <<"\n">>, [global]),
    case Lines of
        [First | Rest] ->
            case strip_cr(First) of
                <<"---">> -> find_frontmatter_end(Rest, [], byte_size(First) + 1);
                _ -> {error, "SKILL.md must begin with YAML frontmatter"}
            end;
        _ ->
            {error, "empty SKILL.md"}
    end.

find_frontmatter_end([], _Acc, _Bytes) ->
    {error, "YAML frontmatter is not closed within 65536 bytes"};
find_frontmatter_end([Line | _Rest], _Acc, Bytes) when
    Bytes + byte_size(Line) + 1 > ?MAX_FRONTMATTER_BYTES
->
    {error, "YAML frontmatter exceeds 65536 bytes"};
find_frontmatter_end([Line | Rest], Acc, Bytes) ->
    case strip_cr(Line) of
        <<"---">> -> parse_yaml(iolist_to_binary(lists:join(<<"\n">>, lists:reverse(Acc))));
        _ -> find_frontmatter_end(Rest, [Line | Acc], Bytes + byte_size(Line) + 1)
    end.

parse_yaml(Yaml) ->
    _ = application:ensure_all_started(yamerl),
    try
        yamerl_constr:string(Yaml, [
            {schema, failsafe},
            {node_mods, []},
            {keep_duplicate_keys, true},
            {ignore_unrecognized_tags, false}
        ])
    of
        [Document] when is_list(Document) -> metadata(Document);
        _ -> {error, "frontmatter must contain one YAML mapping"}
    catch
        _:_ -> {error, "invalid YAML frontmatter"}
    end.

metadata(Document) ->
    case
        lists:all(
            fun
                ({_, _}) -> true;
                (_) -> false
            end,
            Document
        )
    of
        false ->
            {error, "frontmatter must be a YAML mapping"};
        true ->
            case
                {
                    proplists:get_all_values("name", Document),
                    proplists:get_all_values("description", Document)
                }
            of
                {[Name0], [Description0]} when is_list(Name0), is_list(Description0) ->
                    validate_metadata(Name0, Description0);
                {_, []} ->
                    {error, "frontmatter is missing description"};
                {[], [Description0]} when is_list(Description0) ->
                    validate_metadata(undefined, Description0);
                {[_], [_]} ->
                    {error, "name and description must be YAML strings"};
                _ ->
                    {error, "frontmatter has duplicate name or description fields"}
            end
    end.

validate_metadata(Name0, Description0) ->
    try
        Name =
            case Name0 of
                undefined -> undefined;
                _ -> unicode:characters_to_binary(Name0)
            end,
        Description = unicode:characters_to_binary(string:trim(Description0)),
        NameValid = Name =:= undefined orelse valid_name(Name),
        DescriptionValid =
            byte_size(Description) >= 1 andalso
                length(unicode:characters_to_list(Description)) =< 1024,
        case {NameValid, DescriptionValid} of
            {true, true} -> {ok, Name, Description};
            {false, _} -> {error, "frontmatter name is invalid"};
            {_, false} -> {error, "frontmatter description is invalid"}
        end
    catch
        _:_ -> {error, "frontmatter strings must be valid UTF-8"}
    end.

valid_name(Name) ->
    byte_size(Name) >= 1 andalso byte_size(Name) =< 64 andalso
        re:run(
            Name,
            <<"^[a-z0-9]+(?:-[a-z0-9]+)*$">>,
            [{capture, none}, unicode]
        ) =:= match.

strip_cr(<<>>) ->
    <<>>;
strip_cr(Line) ->
    case binary:last(Line) of
        $\r -> binary:part(Line, 0, byte_size(Line) - 1);
        _ -> Line
    end.
