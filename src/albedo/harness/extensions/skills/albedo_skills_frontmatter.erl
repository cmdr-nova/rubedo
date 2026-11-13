-module(albedo_skills_frontmatter).
%% Bounded file I/O and lossless adaptation of yamerl's failsafe terms.
%% Extraction and metadata policy belong to skills/frontmatter.gleam.
-export([read_prefix/2, parse_yaml/1]).

read_prefix(Path, Limit) ->
    case file:open(Path, [read, binary, raw]) of
        {ok, Io} ->
            try file:pread(Io, 0, Limit) of
                {ok, Data} -> {ok, Data};
                eof -> {ok, <<>>};
                {error, _} -> {error, <<"SKILL.md cannot be read">>}
            after
                ok = file:close(Io)
            end;
        {error, _} ->
            {error, <<"SKILL.md cannot be read">>}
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
        Documents -> {ok, [yaml_node(Document) || Document <- Documents]}
    catch
        _:_ -> {error, <<"invalid YAML frontmatter">>}
    end.

yaml_node(Value) when is_list(Value) -> {items, [yaml_node(Item) || Item <- Value]};
yaml_node({Key, Value}) -> {pair, yaml_node(Key), yaml_node(Value)};
yaml_node(Value) when is_integer(Value) -> {character, Value};
yaml_node(_) -> other.
