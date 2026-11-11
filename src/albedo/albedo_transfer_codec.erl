-module(albedo_transfer_codec).
-export([export/8, verify/2, read_chunk/2, survey/5, insert/8, discard/7]).

-define(ROW_BYTES, 33554432).
-define(CHUNK_BYTES, 524288).
-define(MAX_INT, 9223372036854775807).

export({table, Name, Version, Filter, _}, Owner, Db, Sessions, Workspace, Images, Path, Max) when
    is_integer(Max), Max >= 0, Max =< ?MAX_INT
->
    protect(fun() ->
        identifier(Name),
        Columns = columns(Db, Name),
        {Scope, Args} = scope(Sessions, Workspace, Images),
        From = [<<" FROM ">>, quoted(Name), <<" WHERE (">>, Filter, <<")">>],
        Sizes = lists:join(<<" + ">>, [cell_size(C) || C <- Columns]),
        Check = [
            Scope,
            <<"SELECT 1">>,
            From,
            <<" AND (">>,
            Sizes,
            <<") > ">>,
            integer_to_binary(?ROW_BYTES),
            <<" LIMIT 1">>
        ],
        with_statement(Db, Check, Args, fun(Stmt) ->
            case step(Stmt) of
                '$done' -> ok;
                _ -> fail(<<"transfer row exceeds 32 MiB">>)
            end
        end),
        Select = lists:join(<<",">>, [
            [<<"typeof(">>, quoted(C), <<"),">>, quoted(C)]
         || C <- Columns
        ]),
        with_statement(Db, [Scope, <<"SELECT ">>, Select, From], Args, fun(Stmt) ->
            export_file(Stmt, Owner, Name, Version, Columns, Path, Max)
        end)
    end);
export(_, _, _, _, _, _, _, _) ->
    {error, <<"invalid transfer byte limit">>}.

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
        '$done' ->
            {Rows, Bytes, Hash};
        Values ->
            Cells = encode_cells(Values),
            Size = iolist_size(Cells),
            require(Size =< ?ROW_BYTES, <<"transfer row exceeds 32 MiB">>),
            require(Bytes + 4 + Size =< Max, <<"transfer section exceeds byte limit">>),
            Next = write_parts(File, [<<Size:32/unsigned-big>> | Cells], Hash),
            export_rows(Stmt, File, Max, Rows + 1, Bytes + 4 + Size, Next)
    end.

encode_cells([]) ->
    [];
encode_cells([<<"null">>, _ | Rest]) ->
    [<<0>> | encode_cells(Rest)];
encode_cells([<<"integer">>, Value | Rest]) when is_integer(Value) ->
    [<<1, Value:64/signed-big>> | encode_cells(Rest)];
encode_cells([<<"real">>, Value | Rest]) when is_float(Value) ->
    [<<2, Value:64/float-big>> | encode_cells(Rest)];
encode_cells([<<"text">>, Value | Rest]) when is_binary(Value) ->
    valid_utf8(Value),
    [<<3, (byte_size(Value)):32/unsigned-big>>, Value | encode_cells(Rest)];
encode_cells([<<"blob">>, Value | Rest]) when is_binary(Value) ->
    [<<4, (byte_size(Value)):32/unsigned-big>>, Value | encode_cells(Rest)];
encode_cells(_) ->
    fail(<<"invalid SQLite transfer cell">>).

write_parts(_, [], Hash) -> Hash;
write_parts(File, [Part | Rest], Hash) -> write_parts(File, Rest, write_binary(File, Part, Hash)).

write_binary(_, <<>>, Hash) ->
    Hash;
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
        '$done' ->
            lists:reverse(Acc);
        [_, Name | _] ->
            identifier(Name),
            column_rows(Stmt, [Name | Acc]);
        _ ->
            fail(<<"invalid SQLite column metadata">>)
    end.

cell_size(Column) ->
    C = quoted(Column),
    [
        <<"CASE typeof(">>,
        C,
        <<") WHEN 'null' THEN 1 ">>,
        <<"WHEN 'integer' THEN 9 WHEN 'real' THEN 9 ELSE 5 + length(CAST(">>,
        C,
        <<" AS BLOB)) END">>
    ].

scope(Sessions, Workspace, Images) ->
    Values =
        case Sessions of
            [] -> <<"SELECT NULL WHERE 0">>;
            _ -> [<<"VALUES ">>, lists:join(<<",">>, lists:duplicate(length(Sessions), <<"(?)">>))]
        end,
    {
        [
            <<"WITH transfer_scope(id) AS (">>,
            Values,
            <<"), transfer_workspace(path) AS (VALUES (?)), ">>,
            <<"transfer_images(hash) AS (SELECT value FROM json_each(?)) ">>
        ],
        Sessions ++ [Workspace, iolist_to_binary(json:encode(Images))]
    }.

identifier(Name) when is_binary(Name) ->
    require(
        re:run(Name, <<"^[A-Za-z_][A-Za-z0-9_]*$">>, [dollar_endonly, {capture, none}]) =:= match,
        <<"invalid transfer SQL identifier">>
    );
identifier(_) ->
    fail(<<"invalid transfer SQL identifier">>).

quoted(Name) -> [<<"\"">>, Name, <<"\"">>].

with_statement(Db, Sql, Args, Fun) ->
    Stmt =
        case esqlite3:prepare(Db, Sql) of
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
        require(
            is_integer(Rows) andalso Rows >= 0 andalso is_integer(Bytes) andalso
                Bytes >= 0 andalso Bytes =< ?MAX_INT,
            <<"invalid transfer manifest counts">>
        ),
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
verify(_, _) ->
    {error, <<"invalid transfer manifest">>}.

verify_rows(File, _, 0, 0, Hash) ->
    require(file:read(File, 1) =:= eof, <<"trailing transfer bytes">>),
    Hash;
verify_rows(File, Columns, Rows, Bytes, Hash) when Rows > 0, Bytes >= 4 ->
    {Header, H1} = read_hashed(File, 4, Hash),
    <<Size:32/unsigned-big>> = Header,
    require(
        Size =< ?ROW_BYTES andalso Size =< Bytes - 4,
        <<"invalid transfer row length">>
    ),
    {Row, H2} = read_hashed(File, Size, H1),
    verify_cells(Row, Columns),
    verify_rows(File, Columns, Rows - 1, Bytes - Size - 4, H2);
verify_rows(_, _, _, _, _) ->
    fail(<<"transfer row or byte count mismatch">>).

read_hashed(File, Size, Hash) -> read_hashed(File, Size, Hash, []).
read_hashed(_, 0, Hash, Parts) ->
    {iolist_to_binary(lists:reverse(Parts)), Hash};
read_hashed(File, Size, Hash, Parts) ->
    case file:read(File, min(Size, ?CHUNK_BYTES)) of
        {ok, Bin} when byte_size(Bin) > 0 ->
            read_hashed(File, Size - byte_size(Bin), crypto:hash_update(Hash, Bin), [Bin | Parts]);
        _ ->
            fail(<<"truncated or unreadable transfer segment">>)
    end.

verify_cells(<<>>, 0) ->
    ok;
verify_cells(<<0, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<1, _:64/signed-big, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<2, _:64/float-big, Rest/binary>>, N) when N > 0 -> verify_cells(Rest, N - 1);
verify_cells(<<Tag, Size:32/unsigned-big, Rest/binary>>, N) when
    (Tag =:= 3 orelse Tag =:= 4), N > 0, Size =< byte_size(Rest)
->
    <<Value:Size/binary, Tail/binary>> = Rest,
    case Tag of
        3 -> valid_utf8(Value);
        4 -> ok
    end,
    verify_cells(Tail, N - 1);
verify_cells(_, _) ->
    fail(<<"invalid transfer row cells">>).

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
read_chunk(_, _) ->
    {error, <<"invalid transfer chunk offset">>}.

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
    try
        Fun()
    catch
        throw:{transfer_error, Message} -> {error, Message};
        error:_ -> {error, <<"invalid transfer data or operation">>}
    end.

%% ---- insert ----------------------------------------------------------------
%%
%% A segment goes into a table a batch at a time from a cursor: {cursor, Rows,
%% Bytes}, the rows already applied and where the next one starts. Changes are
%% {changes, Shifts, Rewrites, Workspaces, Source, Destination}: an offset per
%% column, a payload rewrite per column, and the columns holding a workspace
%% path that moves from Source to Destination.

%% Reads the whole segment once: the largest value of each shifted column, and
%% whether any row's unique key, apart from shifted or rewritten columns,
%% already exists here.
survey(Db, Path, {segment, _, Name, _, Columns, Rows, _, _}, Changes, Check) ->
    protect(fun() ->
        identifier(Name),
        {changes, Shifts, Rewrites, Workspaces, Source, Destination} = Changes,
        Shifted = [C || {C, _} <- Shifts, lists:member(C, Columns)],
        Skipped = Shifted ++ [C || {C, _} <- Rewrites],
        Probes =
            case Check of
                true ->
                    [
                        probe(Db, Name, Key, Columns)
                     || {_, Key} <- unique_keys(Db, Name),
                        lists:all(fun(C) -> lists:member(C, Columns) end, Key),
                        not lists:any(fun(C) -> lists:member(C, Skipped) end, Key)
                    ];
                false ->
                    []
            end,
        Plan = plan(Db, Name, Columns, {changes, [], [], Workspaces, Source, Destination}),
        Indexes = [index_of(C, Columns) || C <- Shifted],
        {_, {Maxima, Found}} = rows_from(
            Path,
            {cursor, 0, 0},
            Rows,
            Rows,
            ?MAX_INT,
            fun(Cells, {Max, Hit}) ->
                Changed = transform(Name, Columns, Cells, Plan),
                {
                    lists:zipwith(fun(I, M) -> max(M, integer_at(I, Cells)) end, Indexes, Max),
                    Hit orelse lists:any(fun(P) -> exists(P, Changed) end, Probes)
                }
            end,
            {[0 || _ <- Indexes], false}
        ),
        {ok, {lists:zip(Shifted, Maxima), Found}}
    end).

%% Inserts at most MaxRows rows or about MaxBytes of the segment, from the
%% cursor, in the caller's transaction. Keep inserts with OR IGNORE.
insert(
    Db, Path, {segment, _, Name, _, Columns, Rows, _, _}, Changes, Keep, From, MaxRows, MaxBytes
) ->
    protect(fun() ->
        identifier(Name),
        Plan = plan(Db, Name, Columns, Changes),
        Verb =
            case Keep of
                true -> <<"INSERT OR IGNORE INTO ">>;
                false -> <<"INSERT INTO ">>
            end,
        Sql = [
            Verb,
            quoted(Name),
            <<"(">>,
            lists:join(<<",">>, [quoted(C) || C <- Columns]),
            <<") VALUES(">>,
            lists:join(<<",">>, [<<"?">> || _ <- Columns]),
            <<")">>
        ],
        Stmt = prepared(Db, Sql),
        {Cursor, _} = rows_from(
            Path,
            From,
            Rows,
            MaxRows,
            MaxBytes,
            fun(Cells, Acc) ->
                write_row(Db, Stmt, Name, transform(Name, Columns, Cells, Plan)),
                Acc
            end,
            nil
        ),
        {ok, Cursor}
    end).

%% Deletes the rows `insert` added, by each row's primary or first unique
%% key, or one row equal in every column when the table has none.
discard(Db, Path, {segment, _, Name, _, Columns, Rows, _, _}, Changes, From, MaxRows, MaxBytes) ->
    protect(fun() ->
        identifier(Name),
        Plan = plan(Db, Name, Columns, Changes),
        {Key, Where} =
            case
                [
                    K
                 || {_, K} <- unique_keys(Db, Name),
                    lists:all(fun(C) -> lists:member(C, Columns) end, K)
                ]
            of
                [First | _] ->
                    {First, matching(First)};
                %% Without a key, one row equal in every column: a copy the
                %% target had before is not this row.
                [] ->
                    {Columns, [
                        <<"rowid=(SELECT rowid FROM ">>,
                        quoted(Name),
                        <<" WHERE ">>,
                        matching(Columns),
                        <<" LIMIT 1)">>
                    ]}
            end,
        Sql = [<<"DELETE FROM ">>, quoted(Name), <<" WHERE ">>, Where],
        Stmt = prepared(Db, Sql),
        Indexes = [index_of(C, Columns) || C <- Key],
        {Cursor, _} = rows_from(
            Path,
            From,
            Rows,
            MaxRows,
            MaxBytes,
            fun(Cells, Acc) ->
                Changed = transform(Name, Columns, Cells, Plan),
                write_row(Db, Stmt, Name, [lists:nth(I, Changed) || I <- Indexes]),
                Acc
            end,
            nil
        ),
        {ok, Cursor}
    end).

matching(Columns) ->
    lists:join(<<" AND ">>, [[quoted(C), <<" IS ?">>] || C <- Columns]).

rows_from(Path, {cursor, Done, Position}, Total, MaxRows, MaxBytes, Fun, Acc) ->
    File = opened(Path, [read, binary, raw, {read_ahead, ?CHUNK_BYTES}]),
    try
        case file:position(File, Position) of
            {ok, Position} -> ok;
            _ -> fail(<<"cannot seek in transfer segment">>)
        end,
        next_row(File, Fun, Acc, Done, Position, Total, MaxRows, MaxBytes)
    after
        file:close(File)
    end.

next_row(_, _, Acc, Done, Position, Total, Left, Room) when Done >= Total; Left =< 0; Room =< 0 ->
    {{cursor, Done, Position}, Acc};
next_row(File, Fun, Acc, Done, Position, Total, Left, Room) ->
    Size =
        case file:read(File, 4) of
            {ok, <<S:32/unsigned-big>>} when S =< ?ROW_BYTES -> S;
            _ -> fail(<<"truncated or unreadable transfer segment">>)
        end,
    Row =
        case file:read(File, Size) of
            {ok, Bin} when byte_size(Bin) =:= Size -> Bin;
            _ -> fail(<<"truncated or unreadable transfer segment">>)
        end,
    Next = Fun(decode_cells(Row), Acc),
    next_row(File, Fun, Next, Done + 1, Position + 4 + Size, Total, Left - 1, Room - 4 - Size).

decode_cells(<<>>) ->
    [];
decode_cells(<<0, Rest/binary>>) ->
    [null | decode_cells(Rest)];
decode_cells(<<1, V:64/signed-big, Rest/binary>>) ->
    [{integer, V} | decode_cells(Rest)];
decode_cells(<<2, V:64/float-big, Rest/binary>>) ->
    [{real, V} | decode_cells(Rest)];
decode_cells(<<3, S:32/unsigned-big, V:S/binary, Rest/binary>>) ->
    [{text, V} | decode_cells(Rest)];
decode_cells(<<4, S:32/unsigned-big, V:S/binary, Rest/binary>>) ->
    [{blob, V} | decode_cells(Rest)];
decode_cells(_) ->
    fail(<<"invalid transfer row cells">>).

%% What happens to each column's cell, in column order. A nullable reference
%% declared ON DELETE SET NULL to a row this database lacks becomes NULL, as it
%% would had that row been deleted here.
plan(Db, Name, Columns, {changes, Shifts, Rewrites, Workspaces, Source, Destination}) ->
    Nulls = set_null_references(Db, Name),
    [
        lists:append([
            [{shift, Offset} || {C, Offset} <- Shifts, C =:= Column],
            [{workspace, Source, Destination} || lists:member(Column, Workspaces)],
            [{rewrite, Rewrite} || {C, Rewrite} <- Rewrites, C =:= Column],
            [{reference, Probe} || {C, Probe} <- Nulls, C =:= Column]
        ])
     || Column <- Columns
    ].

transform(Name, Columns, Cells, Plan) ->
    lists:zipwith3(
        fun(Column, Cell, Steps) ->
            lists:foldl(fun(Step, C) -> change(Name, Column, Step, C) end, Cell, Steps)
        end,
        Columns,
        Cells,
        Plan
    ).

%% Numbers start at 1: zero and below are sentinels and stay.
change(_, _, {shift, _}, null) ->
    null;
change(_, _, {shift, Offset}, {integer, V}) when V > 0 ->
    require(V =< ?MAX_INT - Offset, <<"shifted transfer number overflows">>),
    {integer, V + Offset};
change(_, _, {shift, _}, {integer, V}) ->
    {integer, V};
change(Name, Column, {shift, _}, _) ->
    fail(iolist_to_binary([Name, <<".">>, Column, <<" holds a value that is not a number">>]));
change(_, _, {workspace, Source, Destination}, {text, V}) ->
    Size = byte_size(Source),
    case V of
        Source ->
            {text, Destination};
        <<Source:Size/binary, "/", Rest/binary>> ->
            {text, <<Destination/binary, "/", Rest/binary>>};
        _ ->
            {text, V}
    end;
change(_, _, {workspace, _, _}, Cell) ->
    Cell;
change(Name, Column, {rewrite, Rewrite}, {Type, V}) when Type =:= text; Type =:= blob ->
    case Rewrite(V) of
        {ok, New} when is_binary(New) ->
            case Type of
                text -> valid_utf8(New);
                blob -> ok
            end,
            {Type, New};
        {error, Reason} ->
            fail(iolist_to_binary([Name, <<".">>, Column, <<": ">>, Reason]))
    end;
change(_, _, {rewrite, _}, Cell) ->
    Cell;
change(_, _, {reference, _}, null) ->
    null;
change(_, _, {reference, Probe}, Cell) ->
    case exists(Probe, [Cell]) of
        true -> Cell;
        false -> null
    end.

write_row(Db, Stmt, Name, Cells) ->
    try
        bind_cells(Stmt, 1, Cells),
        case esqlite3:step(Stmt) of
            '$done' ->
                ok;
            {error, _} ->
                #{errmsg := Message} = esqlite3:error_info(Db),
                fail(iolist_to_binary([Name, <<": ">>, Message]))
        end
    after
        esqlite3:reset(Stmt)
    end.

bind_cells(_, _, []) ->
    ok;
bind_cells(Stmt, I, [Cell | Rest]) ->
    checked(
        case Cell of
            null -> esqlite3:bind_null(Stmt, I);
            {integer, V} -> esqlite3:bind_int64(Stmt, I, V);
            {real, V} -> esqlite3:bind_double(Stmt, I, V);
            {text, V} -> esqlite3:bind_text(Stmt, I, V);
            {blob, V} -> esqlite3:bind_blob(Stmt, I, V)
        end
    ),
    bind_cells(Stmt, I + 1, Rest).

%% A prepared `SELECT 1` over Key, with the positions of its cells in a row.
probe(Db, Name, Key, Columns) ->
    Sql = [
        <<"SELECT 1 FROM ">>,
        quoted(Name),
        <<" WHERE ">>,
        lists:join(<<" AND ">>, [[quoted(C), <<"=?">>] || C <- Key]),
        <<" LIMIT 1">>
    ],
    {prepared(Db, Sql), [index_of(C, Columns) || C <- Key]}.

%% Whether a row with these key cells exists; a NULL key cell never matches.
exists({Stmt, Indexes}, Cells) ->
    Key = [lists:nth(I, Cells) || I <- Indexes],
    case lists:member(null, Key) of
        true ->
            false;
        false ->
            try
                bind_cells(Stmt, 1, Key),
                case esqlite3:step(Stmt) of
                    '$done' -> false;
                    [_] -> true;
                    _ -> fail(<<"cannot read transfer query">>)
                end
            after
                esqlite3:reset(Stmt)
            end
    end.

%% The table's unique keys, primary key first: [{Origin, Columns}].
unique_keys(Db, Name) ->
    Info = all_rows(Db, [<<"PRAGMA table_info(">>, quoted(Name), <<")">>]),
    RowId =
        case [{C, T} || [_, C, T, _, _, Pk] <- Info, Pk > 0] of
            [{Column, Type}] ->
                case string:uppercase(Type) of
                    <<"INTEGER">> -> [{<<"pk">>, [Column]}];
                    _ -> []
                end;
            _ ->
                []
        end,
    Indexes = [
        {Origin, index_columns(Db, Index)}
     || [_, Index, 1, Origin, 0] <- all_rows(Db, [<<"PRAGMA index_list(">>, quoted(Name), <<")">>])
    ],
    Keys = RowId ++ [Key || {_, Columns} = Key <- Indexes, Columns =/= expression],
    lists:sort(fun({A, _}, {B, _}) -> A =:= <<"pk">> orelse B =/= <<"pk">> end, Keys).

index_columns(Db, Index) ->
    Names = [N || [_, _, N] <- all_rows(Db, [<<"PRAGMA index_info(">>, quoted(Index), <<")">>])],
    case lists:member(undefined, Names) of
        true -> expression;
        false -> Names
    end.

%% Single-column references declared ON DELETE SET NULL: [{Column, Probe}].
set_null_references(Db, Name) ->
    References = all_rows(Db, [<<"PRAGMA foreign_key_list(">>, quoted(Name), <<")">>]),
    [
        {From, probe(Db, Parent, [To], [To])}
     || [Id, 0, Parent, From, To, _, <<"SET NULL">>, _] <- References,
        is_binary(To),
        length([R || [I | _] = R <- References, I =:= Id]) =:= 1
    ].

all_rows(Db, Sql) ->
    with_statement(Db, Sql, [], fun(Stmt) -> collect_rows(Stmt, []) end).

collect_rows(Stmt, Acc) ->
    case step(Stmt) of
        '$done' -> lists:reverse(Acc);
        Row -> collect_rows(Stmt, [Row | Acc])
    end.

prepared(Db, Sql) ->
    case esqlite3:prepare(Db, Sql) of
        {ok, Stmt} ->
            Stmt;
        _ ->
            #{errmsg := Message} = esqlite3:error_info(Db),
            fail(iolist_to_binary([<<"cannot prepare transfer statement: ">>, Message]))
    end.

index_of(Column, Columns) -> index_of(Column, Columns, 1).
index_of(Column, [Column | _], I) -> I;
index_of(Column, [_ | Rest], I) -> index_of(Column, Rest, I + 1);
index_of(_, [], _) -> fail(<<"transfer column is missing">>).

integer_at(I, Cells) ->
    case lists:nth(I, Cells) of
        {integer, V} -> V;
        _ -> 0
    end.
