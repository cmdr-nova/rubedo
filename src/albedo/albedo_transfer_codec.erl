-module(albedo_transfer_codec).
-export([export/7, verify/2, read_chunk/2]).

-define(ROW_BYTES, 33554432).
-define(CHUNK_BYTES, 524288).
-define(MAX_INT, 9223372036854775807).

export({table, Name, Version, Filter, _}, Owner, Db, Sessions, Workspace, Path, Max)
        when is_integer(Max), Max >= 0, Max =< ?MAX_INT ->
    protect(fun() ->
        identifier(Name),
        Columns = columns(Db, Name),
        {Scope, Args} = scope(Sessions, Workspace),
        From = [<<" FROM ">>, quoted(Name), <<" WHERE (">>, Filter, <<")">>],
        Sizes = lists:join(<<" + ">>, [cell_size(C) || C <- Columns]),
        Check = [Scope, <<"SELECT 1">>, From, <<" AND (">>, Sizes,
            <<") > ">>, integer_to_binary(?ROW_BYTES), <<" LIMIT 1">>],
        with_statement(Db, Check, Args, fun(Stmt) ->
            case step(Stmt) of
                '$done' -> ok;
                _ -> fail(<<"transfer row exceeds 32 MiB">>)
            end
        end),
        Select = lists:join(<<",">>, [[<<"typeof(">>, quoted(C), <<"),">>, quoted(C)]
            || C <- Columns]),
        with_statement(Db, [Scope, <<"SELECT ">>, Select, From], Args, fun(Stmt) ->
            export_file(Stmt, Owner, Name, Version, Columns, Path, Max)
        end)
    end);
export(_, _, _, _, _, _, _) -> {error, <<"invalid transfer byte limit">>}.

export_file(Stmt, Owner, Name, Version, Columns, Path, Max) ->
    File = opened(Path, [write, binary, raw, exclusive]),
    try
        {Rows, Bytes, Hash} = export_rows(Stmt, File, Max, 0, 0, crypto:hash_init(sha256)),
        checked(file:sync(File)),
        checked(file:close(File)),
        {ok, {segment, Owner, Name, Version, Columns, Rows, Bytes, digest(Hash)}}
    catch
        Class:Reason:Stack ->
            file:close(File),
            file:delete(Path),
            erlang:raise(Class, Reason, Stack)
    end.

export_rows(Stmt, File, Max, Rows, Bytes, Hash) ->
    case step(Stmt) of
        '$done' -> {Rows, Bytes, Hash};
        Values ->
            Cells = encode_cells(Values),
            Size = iolist_size(Cells),
            require(Size =< ?ROW_BYTES, <<"transfer row exceeds 32 MiB">>),
            require(Bytes + 4 + Size =< Max, <<"transfer section exceeds byte limit">>),
            Next = write_parts(File, [<<Size:32/unsigned-big>> | Cells], Hash),
            export_rows(Stmt, File, Max, Rows + 1, Bytes + 4 + Size, Next)
    end.

encode_cells([]) -> [];
encode_cells([<<"null">>, _ | Rest]) -> [<<0>> | encode_cells(Rest)];
encode_cells([<<"integer">>, Value | Rest]) when is_integer(Value) ->
    [<<1, Value:64/signed-big>> | encode_cells(Rest)];
encode_cells([<<"real">>, Value | Rest]) when is_float(Value) ->
    [<<2, Value:64/float-big>> | encode_cells(Rest)];
encode_cells([<<"text">>, Value | Rest]) when is_binary(Value) ->
    valid_utf8(Value),
    [<<3, (byte_size(Value)):32/unsigned-big>>, Value | encode_cells(Rest)];
encode_cells([<<"blob">>, Value | Rest]) when is_binary(Value) ->
    [<<4, (byte_size(Value)):32/unsigned-big>>, Value | encode_cells(Rest)];
encode_cells(_) -> fail(<<"invalid SQLite transfer cell">>).

write_parts(_, [], Hash) -> Hash;
write_parts(File, [Part | Rest], Hash) ->
    write_parts(File, Rest, write_binary(File, Part, Hash)).

write_binary(_, <<>>, Hash) -> Hash;
write_binary(File, Bin, Hash) ->
    Size = min(byte_size(Bin), ?CHUNK_BYTES),
    <<Chunk:Size/binary, Rest/binary>> = Bin,
    checked(file:write(File, Chunk)),
    write_binary(File, Rest, crypto:hash_update(Hash, Chunk)).

columns(Db, Name) ->
    with_statement(Db, [<<"PRAGMA table_info(">>, quoted(Name), <<")">>], [], fun(Stmt) ->
        Names = column_rows(Stmt, []),
        require(Names =/= [], <<"transfer table has no columns">>),
        Names
    end).

column_rows(Stmt, Acc) ->
    case step(Stmt) of
        '$done' -> lists:reverse(Acc);
        [_, Name | _] -> identifier(Name), column_rows(Stmt, [Name | Acc]);
        _ -> fail(<<"invalid SQLite column metadata">>)
    end.

cell_size(Column) ->
    C = quoted(Column),
    [<<"CASE typeof(">>, C, <<") WHEN 'null' THEN 1 ">>,
        <<"WHEN 'integer' THEN 9 WHEN 'real' THEN 9 ELSE 5 + length(CAST(">>,
        C, <<" AS BLOB)) END">>].

scope(Sessions, Workspace) ->
    Values = case Sessions of
        [] -> <<"SELECT NULL WHERE 0">>;
        _ -> [<<"VALUES ">>, lists:join(<<",">>, lists:duplicate(length(Sessions), <<"(?)">>))]
    end,
    {[<<"WITH transfer_scope(id) AS (">>, Values,
        <<"), transfer_workspace(path) AS (VALUES (?)) ">>], Sessions ++ [Workspace]}.

identifier(Name) when is_binary(Name) ->
    require(re:run(Name, <<"^[A-Za-z_][A-Za-z0-9_]*$">>, [dollar_endonly, {capture, none}]) =:= match,
        <<"invalid transfer SQL identifier">>);
identifier(_) -> fail(<<"invalid transfer SQL identifier">>).

quoted(Name) -> [<<"\"">>, Name, <<"\"">>].

with_statement(Db, Sql, Args, Fun) ->
    Stmt = case esqlite3:prepare(Db, Sql) of
        {ok, S} -> S;
        _ -> fail(<<"cannot prepare transfer query">>)
    end,
    try
        checked(esqlite3:bind(Stmt, Args)),
        Fun(Stmt)
    after
        esqlite3:reset(Stmt)
    end.

step(Stmt) ->
    case esqlite3:step(Stmt) of
        {error, _} -> fail(<<"cannot read transfer query">>);
        Row -> Row
    end.

verify(Path, {segment, _, _, _, Columns, Rows, Bytes, Expected}) ->
    protect(fun() ->
        require(is_integer(Rows) andalso Rows >= 0 andalso is_integer(Bytes)
            andalso Bytes >= 0 andalso Bytes =< ?MAX_INT, <<"invalid transfer manifest counts">>),
        require(Columns =/= [], <<"transfer manifest has no columns">>),
        lists:foreach(fun identifier/1, Columns),
        File = opened(Path, [read, binary, raw, {read_ahead, ?CHUNK_BYTES}]),
        try
            Hash = verify_rows(File, length(Columns), Rows, Bytes, crypto:hash_init(sha256)),
            require(digest(Hash) =:= Expected, <<"transfer digest mismatch">>),
            {ok, nil}
        after
            file:close(File)
        end
    end);
verify(_, _) -> {error, <<"invalid transfer manifest">>}.

verify_rows(File, _, 0, 0, Hash) ->
    require(file:read(File, 1) =:= eof, <<"trailing transfer bytes">>),
    Hash;
verify_rows(File, Columns, Rows, Bytes, Hash) when Rows > 0, Bytes >= 4 ->
    {Header, H1} = read_hashed(File, 4, Hash),
    <<Size:32/unsigned-big>> = Header,
    require(Size =< ?ROW_BYTES andalso Size =< Bytes - 4,
        <<"invalid transfer row length">>),
    {Row, H2} = read_hashed(File, Size, H1),
    verify_cells(Row, Columns),
    verify_rows(File, Columns, Rows - 1, Bytes - Size - 4, H2);
verify_rows(_, _, _, _, _) -> fail(<<"transfer row or byte count mismatch">>).

read_hashed(File, Size, Hash) -> read_hashed(File, Size, Hash, []).
read_hashed(_, 0, Hash, Parts) -> {iolist_to_binary(lists:reverse(Parts)), Hash};
read_hashed(File, Size, Hash, Parts) ->
    case file:read(File, min(Size, ?CHUNK_BYTES)) of
        {ok, Bin} when byte_size(Bin) > 0 ->
            read_hashed(File, Size - byte_size(Bin), crypto:hash_update(Hash, Bin), [Bin | Parts]);
        _ -> fail(<<"truncated or unreadable transfer segment">>)
    end.

verify_cells(<<>>, 0) -> ok;
verify_cells(<<0, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<1, _:64/signed-big, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<2, _:64/float-big, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<Tag, Size:32/unsigned-big, Rest/binary>>, N)
        when (Tag =:= 3 orelse Tag =:= 4), N > 0, Size =< byte_size(Rest) ->
    <<Value:Size/binary, Tail/binary>> = Rest,
    case Tag of 3 -> valid_utf8(Value); 4 -> ok end,
    verify_cells(Tail, N - 1);
verify_cells(_, _) -> fail(<<"invalid transfer row cells">>).

valid_utf8(Value) ->
    case unicode:characters_to_binary(Value, utf8, utf8) of
        Value -> ok;
        _ -> fail(<<"invalid UTF-8 transfer text">>)
    end.

read_chunk(Path, Offset) when is_integer(Offset), Offset >= 0, Offset =< ?MAX_INT ->
    protect(fun() ->
        File = opened(Path, [read, binary, raw]),
        try
            case file:pread(File, Offset, ?CHUNK_BYTES) of
                {ok, Bin} -> {ok, Bin};
                eof -> {ok, <<>>};
                _ -> fail(<<"cannot read transfer chunk">>)
            end
        after
            file:close(File)
        end
    end);
read_chunk(_, _) -> {error, <<"invalid transfer chunk offset">>}.

opened(Path, Modes) ->
    case file:open(Path, Modes) of
        {ok, File} -> File;
        _ -> fail(<<"cannot open transfer segment">>)
    end.

checked(ok) -> ok;
checked(_) -> fail(<<"transfer SQLite or file operation failed">>).

require(true, _) -> ok;
require(false, Message) -> fail(Message).

fail(Message) -> throw({transfer_error, Message}).

digest(Hash) -> binary:encode_hex(crypto:hash_final(Hash), lowercase).

protect(Fun) ->
    try Fun()
    catch
        throw:{transfer_error, Message} -> {error, Message};
        error:_ -> {error, <<"invalid transfer data or operation">>}
    end.
