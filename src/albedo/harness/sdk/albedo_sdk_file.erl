-module(albedo_sdk_file).
-export([read/1, home_read/2, home_write/3, home_read_optional/2, ensure_parent/1, is_regular/1]).

read(Path) ->
    case file:read_file(Path) of
        {ok, Bytes} -> {ok, Bytes};
        _ -> {error, nil}
    end.

home_read(Home, Name) -> read(filename:join(Home, Name)).

home_write(Home, Name, Text) ->
    case albedo_credentials:write(filename:join(Home, Name), Text) of
        ok -> {ok, nil};
        _ -> {error, nil}
    end.

home_read_optional(Home, Name) ->
    case file:read_file(filename:join(Home, Name)) of
        {ok, Bytes} -> {ok, {some, Bytes}};
        {error, enoent} -> {ok, none};
        _ -> {error, nil}
    end.

ensure_parent(Path) ->
    _ = filelib:ensure_dir(Path),
    nil.

is_regular(Path) -> filelib:is_regular(Path).
