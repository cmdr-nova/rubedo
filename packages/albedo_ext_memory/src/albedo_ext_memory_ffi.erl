%% File and lock primitives for project memory. The memory policy,
%% snapshots, import recovery, receipts, and digests live in files.gleam.
%%
%% This stays Erlang for what no SDK helper provides: file errors with their
%% posix reason, appends, synced exclusive temporary files, directory
%% listings, and a global lock per workspace.
-module(albedo_ext_memory_ffi).
-export([
    join/1,
    info/1,
    read/1,
    append/2,
    atomic_write/2,
    ensure_path/1,
    ensure_dir/1,
    list_dir/1,
    journals/1,
    with_lock/2
]).
-include_lib("kernel/include/file.hrl").

join(Parts) -> filename:join(Parts).

%% missing, {found, Regular, Size}, or {info_failed, Reason}.
info(Path) ->
    case file:read_file_info(Path) of
        {error, enoent} -> missing;
        {ok, #file_info{type = Type, size = Size}} -> {found, Type =:= regular, Size};
        {error, Reason} -> {info_failed, reason(Reason)}
    end.

read(Path) ->
    case file:read_file(Path) of
        {ok, Bytes} -> {ok, Bytes};
        {error, Reason} -> {error, {read_error, Reason =:= enoent, reason(Reason)}}
    end.

append(Path, Bytes) ->
    case file:write_file(Path, Bytes, [append]) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason(Reason)}
    end.

ensure_path(Dir) -> done(filelib:ensure_path(Dir)).

ensure_dir(Path) -> done(filelib:ensure_dir(Path)).

done(ok) -> {ok, nil};
done({error, Reason}) -> {error, reason(Reason)}.

%% {ok, Names}, or {error, {list_error, Missing, Reason}}.
list_dir(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> {ok, [unicode:characters_to_binary(N) || N <- Names]};
        {error, Reason} -> {error, {list_error, Reason =:= enoent, reason(Reason)}}
    end.

%% A workspace's journal files relative to its root, sorted.
journals(Root) ->
    [
        unicode:characters_to_binary(J)
     || J <- lists:sort(filelib:wildcard("journal/*.md", binary_to_list(Root)))
    ].

with_lock(Root, Fun) ->
    case global:trans({{?MODULE, Root}, self()}, Fun) of
        aborted -> {error, <<"memory workspace lock unavailable">>};
        Result -> Result
    end.

atomic_write(Path, Bytes) ->
    Temp = <<Path/binary, ".", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Result =
        case file:open(Temp, [write, binary, exclusive, raw]) of
            {ok, Handle} ->
                Written =
                    case file:write(Handle, Bytes) of
                        ok -> file:sync(Handle);
                        {error, _} = Error -> Error
                    end,
                Closed = file:close(Handle),
                case {Written, Closed} of
                    {ok, ok} -> file:rename(Temp, Path);
                    {{error, Reason}, _} -> {error, Reason};
                    {_, {error, Reason}} -> {error, Reason}
                end;
            {error, Reason} ->
                {error, Reason}
        end,
    case Result of
        ok ->
            {ok, nil};
        {error, Failure} ->
            _ = file:delete(Temp),
            {error, reason(Failure)}
    end.

reason(Reason) -> unicode:characters_to_binary(file:format_error(Reason)).
