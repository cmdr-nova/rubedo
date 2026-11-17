%% File primitives for project memory. The memory policy, snapshots, import
%% recovery, receipts, and digests live in files.gleam, which reaches paths,
%% file information, directory listings, atomic replacement and the workspace
%% lock through albedo_file.
%%
%% This stays Erlang for what albedo_file does not provide: reads and
%% directory creation that keep their failure's reason, appends, and the
%% journal glob.
-module(albedo_ext_memory_ffi).
-export([
    read/1,
    append/2,
    ensure_path/1,
    ensure_dir/1,
    journals/1
]).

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

%% A workspace's journal files relative to its root, sorted.
journals(Root) ->
    [
        unicode:characters_to_binary(J)
     || J <- lists:sort(filelib:wildcard("journal/*.md", binary_to_list(Root)))
    ].

reason(Reason) -> unicode:characters_to_binary(file:format_error(Reason)).
