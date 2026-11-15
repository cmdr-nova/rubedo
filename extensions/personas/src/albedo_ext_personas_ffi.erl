-module(albedo_ext_personas_ffi).
-export([
    read_file/1,
    parse_yaml/1,
    absolute/1,
    path_type/1,
    extension/1,
    basename/1,
    dirname/1,
    join/2,
    list_directory/1
]).
-include_lib("kernel/include/file.hrl").

read_file(Path) ->
    try
        {ok, read(Path, 262144)}
    catch
        throw:{invalid, Reason} -> {error, Reason};
        _:_ -> {error, <<"cannot read persona file">>}
    end.

parse_yaml(Data) ->
    try
        {ok, yaml_mapping(Data)}
    catch
        throw:{invalid, Reason} -> {error, Reason};
        _:_ -> {error, <<"invalid persona file or YAML frontmatter">>}
    end.

absolute(Path) -> filename:absname(Path).
path_type(Path) ->
    case filename:pathtype(Path) of
        absolute -> true;
        _ -> false
    end.
extension(Path) -> filename:extension(Path).
basename(Path) -> filename:basename(Path, <<".md">>).
dirname(Path) -> filename:dirname(Path).
join(Dir, Path) -> filename:join(Dir, Path).

%% No Gleam filesystem API exposes directory listing with native error reasons.
list_directory(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> {ok, [unicode:characters_to_binary(Name) || Name <- Names]};
        {error, enoent} -> {ok, []};
        {error, Reason} -> {error, unicode:characters_to_binary(file:format_error(Reason))}
    end.

ensure(true, _) -> ok;
ensure(false, Reason) -> throw({invalid, unicode:characters_to_binary(Reason)}).
read(Path, Limit) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular}} -> ok;
        _ -> throw({invalid, <<"persona source must be a regular file">>})
    end,
    case file:open(Path, [read, binary, raw]) of
        {ok, F} ->
            try
                case file:read(F, Limit + 1) of
                    {ok, B} ->
                        ensure(byte_size(B) =< Limit, "persona file exceeds byte limit"),
                        ensure(
                            is_binary(unicode:characters_to_binary(B, utf8, utf8)),
                            "persona must be UTF-8"
                        ),
                        B;
                    eof ->
                        <<>>;
                    _ ->
                        throw({invalid, <<"cannot read persona file">>})
                end
            after
                file:close(F)
            end;
        _ ->
            throw({invalid, <<"cannot open persona file">>})
    end.
yaml_mapping(Data) ->
    _ = application:ensure_all_started(yamerl),
    %% Tokenization cannot expand aliases. Reject them before constructing values.
    _ = yamerl_parser:string(Data, [
        {token_fun, fun(Token) ->
            case element(1, Token) of
                yamerl_alias -> throw({invalid, <<"YAML aliases are not supported">>});
                yamerl_anchor -> throw({invalid, <<"YAML anchors are not supported">>});
                _ -> ok
            end
        end}
    ]),
    [Doc] = yamerl_constr:string(Data, [
        {str_node_as_binary, true},
        {schema, failsafe},
        {node_mods, []},
        {keep_duplicate_keys, true},
        {ignore_unrecognized_tags, false}
    ]),
    Doc.
