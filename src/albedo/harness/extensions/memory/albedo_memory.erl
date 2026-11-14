%% File, lock, and term-format primitives for project memory. The memory
%% policy, snapshots, and import recovery live in files.gleam.
%%
%% This stays Erlang for what no SDK helper provides: file errors with their
%% posix reason, appends, synced exclusive temporary files, directory
%% listings, a global lock per workspace, and the external term format the
%% import receipts and transfer digests have always used.
-module(albedo_memory).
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
    with_lock/2,
    term_digest/1,
    encode_receipt/1,
    decode_receipt/1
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

term_digest(Term) -> crypto:hash(sha256, term_to_binary(Term)).

encode_receipt(State) -> term_to_binary({1, State}).

%% {ok, {done, Sources}}, {ok, {pending, Sources, Before, After}}, or
%% {error, Reason}.
decode_receipt(Bytes) ->
    try binary_to_term(Bytes, [safe]) of
        {1, {done, Sources} = State} when is_list(Sources) ->
            sources(State, Sources);
        {1, {pending, Sources, Before, After} = State} when
            is_list(Sources), is_binary(Before), is_binary(After)
        ->
            sources(State, Sources);
        _ ->
            {error, <<"invalid memory import receipt">>}
    catch
        error:badarg -> {error, <<"invalid memory import receipt">>}
    end.

sources(State, Sources) ->
    Valid = fun
        ({Key, Digest}) -> is_binary(Key) andalso is_binary(Digest);
        (_) -> false
    end,
    case lists:all(Valid, Sources) of
        true -> {ok, State};
        false -> {error, <<"invalid memory import sources">>}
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
