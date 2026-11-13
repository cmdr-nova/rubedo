-module(albedo_sdk_file).
-export([
    read/1,
    home_read/2,
    home_write/3,
    home_read_optional/2,
    ensure_parent/1,
    is_regular/1,
    read_range/3,
    with_lock/3,
    with_lock_timeout/4
]).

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

read_range(_Path, Offset, Limit) when Offset < 0; Limit < 0 ->
    {error, invalid_range};
read_range(Path, Offset, Limit) ->
    case file:open(Path, [read, binary, raw]) of
        {ok, Io} ->
            try
                case file:pread(Io, Offset, Limit) of
                    {ok, Bytes} -> {ok, Bytes};
                    eof -> {ok, <<>>};
                    {error, _} -> {error, unavailable}
                end
            catch
                error:badarg -> {error, invalid_range}
            after
                file:close(Io)
            end;
        {error, _} ->
            {error, unavailable}
    end.

with_lock(Home, Name, Run) ->
    with_lock_timeout(Home, Name, infinity, Run).

with_lock_timeout(Home, Name, Timeout, Run) ->
    Path = filename:absname(filename:join(Home, Name)),
    case albedo_lock:trans({?MODULE, Path}, Run, Timeout) of
        {ok, Value} -> {ok, Value};
        busy -> {error, nil}
    end.
