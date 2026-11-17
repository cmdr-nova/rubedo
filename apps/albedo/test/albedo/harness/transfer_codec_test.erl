%% Checks the transfer wire format at byte level: framing, hash and type
%% violations an export never writes, which E2E cannot produce on purpose;
%% and the import's cell rules (sentinels, overflow, references, a batch
%% cursor resumed mid-segment), which E2E reaches only by chance.
-module(transfer_codec_test).
-export([
    roundtrip_test/0,
    scope_test/0,
    empty_test/0,
    chunked_test/0,
    malformed_test/0,
    limits_test/0,
    images_test/0,
    insert_test/0,
    survey_test/0,
    discard_test/0,
    golden_test/0
]).

-define(CHUNK, 524288).

%% Segments written before the codec moved from Erlang to Gleam must stay
%% byte-identical: these bytes and digest come from that Erlang encoder.
golden_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE g (session_id TEXT, n, r, t, b)"),
        ok = esqlite3:exec(
            Db,
            "INSERT INTO g VALUES ('s1', 0, -0.25, '', x''), "
            "('s1', -1, 1e300, 'caf\xc3\xa9 \xe2\x9c\x93', x'deadbeef'), "
            "('s2', 9223372036854775807, NULL, NULL, NULL), "
            "('s1', 42, 3.0, 'line' || char(10) || 'next', zeroblob(3)), "
            "('s3', 1, 1.0, 'out', x'00')"
        ),
        Path = filename:join(Dir, "seg"),
        Digest = <<"f2363bc8f5330d267c59396dc5e34f6f9026b4ed9cff95e1977db08c5b0dfe6c">>,
        Golden = binary:decode_hex(<<
            "000000230300000002733101000000000000000002bfd0000000000000030000"
            "00000400000000000000300300000002733101ffffffffffffffff027e37e43c"
            "8800759c0300000009636166c3a920e29c930400000004deadbeef0000001303"
            "000000027332017fffffffffffffff0000000000002f03000000027331010000"
            "00000000002a02400800000000000003000000096c696e650a6e657874040000"
            "0003000000"
        >>),
        {ok, Segment} = 'albedo@transfer@codec':export(
            table(<<"g">>, <<"session_id IN (SELECT id FROM transfer_scope)">>),
            <<"owner">>,
            Db,
            [<<"s1">>, <<"s2">>],
            <<"/w">>,
            [],
            Path,
            1 bsl 40
        ),
        {segment, <<"owner">>, <<"g">>, 1, [<<"session_id">>, <<"n">>, <<"r">>, <<"t">>, <<"b">>],
            4, 165, Digest} = Segment,
        {ok, Golden} = file:read_file(Path),
        {ok, nil} = 'albedo@transfer@codec':verify(Path, Segment)
    end).

roundtrip_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, v)"),
        Rows = [
            {"NULL", <<0>>},
            {"-9223372036854775808", <<1, 16#8000000000000000:64>>},
            {"1.5", <<2, 1.5:64/float>>},
            {"'h\xc3\xa9'", <<3, 3:32, "h", 16#c3, 16#a9>>},
            {"x'00ff'", <<4, 2:32, 0, 255>>}
        ],
        lists:foreach(
            fun({Value, _}) ->
                ok = esqlite3:exec(Db, ["INSERT INTO t VALUES ('a', ", Value, ")"])
            end,
            Rows
        ),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(
            Db, <<"session_id IN (SELECT id FROM transfer_scope)">>, [<<"a">>], Path
        ),
        {segment, <<"owner">>, <<"t">>, 1, [<<"session_id">>, <<"v">>], 5, Bytes, Digest} = Segment,
        Expected = iolist_to_binary([frame([<<3, 1:32, "a">>, Cell]) || {_, Cell} <- Rows]),
        Bytes = byte_size(Expected),
        Digest = hex(Expected),
        {ok, Expected} = file:read_file(Path),
        {ok, nil} = 'albedo@transfer@codec':verify(Path, Segment)
    end).

scope_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, ws TEXT)"),
        ok = esqlite3:exec(
            Db, "INSERT INTO t VALUES ('a', '/x'), ('b', '/w'), ('c', '/x'), ('a''); --', '/x')"
        ),
        Filter =
            <<"session_id IN (SELECT id FROM transfer_scope) OR ws = (SELECT path FROM transfer_workspace)">>,
        Path = filename:join(Dir, "seg"),
        {ok, {segment, _, _, _, _, 2, _, _}} = 'albedo@transfer@codec':export(
            table(<<"t">>, Filter), <<"owner">>, Db, [<<"a">>], <<"/w">>, [], Path, 1 bsl 40
        ),
        {ok, Bin} = file:read_file(Path),
        nomatch = binary:match(Bin, <<"c">>),
        nomatch = binary:match(Bin, <<"--">>)
    end).

empty_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT)"),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES ('a')"),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"session_id IN (SELECT id FROM transfer_scope)">>, [], Path),
        {segment, _, _, _, [<<"session_id">>], 0, 0, Digest} = Segment,
        Digest = hex(<<>>),
        {ok, nil} = 'albedo@transfer@codec':verify(Path, Segment),
        {ok, <<>>} = 'albedo@transfer@codec':read_chunk(Path, 0)
    end).

chunked_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, b BLOB)"),
        ok = esqlite3:exec(
            Db, "INSERT INTO t VALUES ('a', randomblob(1500000)), ('a', randomblob(700000))"
        ),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"1">>, [], Path),
        {segment, _, _, _, _, 2, Bytes, _} = Segment,
        {ok, nil} = 'albedo@transfer@codec':verify(Path, Segment),
        {ok, First} = 'albedo@transfer@codec':read_chunk(Path, 0),
        ?CHUNK = byte_size(First),
        {ok, Whole} = file:read_file(Path),
        Whole = read_all(Path, 0, []),
        Bytes = byte_size(Whole),
        {ok, <<>>} = 'albedo@transfer@codec':read_chunk(Path, Bytes),
        {error, _} = 'albedo@transfer@codec':read_chunk(Path, -1)
    end).

malformed_test() ->
    fixture(fun(_Db, Dir) ->
        Good = frame([<<3, 2:32, "ok">>]),
        Cases = [
            {<<Good/binary, 0>>, 1},
            {binary:part(Good, 0, byte_size(Good) - 1), 1},
            {<<6:32, 3, 2:32, "o">>, 1},
            {<<1:32, 9>>, 1},
            {frame([<<3, 1:32, 255>>]), 1},
            {frame([<<0>>, <<0>>]), 1},
            {Good, 2},
            {frame([<<1, 1:32>>]), 1}
        ],
        Path = filename:join(Dir, "seg"),
        lists:foreach(
            fun({Bin, Rows}) ->
                ok = file:write_file(Path, Bin),
                {error, _} = 'albedo@transfer@codec':verify(Path, manifest(Rows, Bin, hex(Bin)))
            end,
            Cases
        ),
        ok = file:write_file(Path, Good),
        {ok, nil} = 'albedo@transfer@codec':verify(Path, manifest(1, Good, hex(Good))),
        {error, _} = 'albedo@transfer@codec':verify(Path, manifest(1, Good, hex(<<"other">>))),
        Huge = <<33554433:32>>,
        ok = file:write_file(Path, Huge),
        {error, _} = 'albedo@transfer@codec':verify(
            Path, {segment, <<"owner">>, <<"t">>, 1, [<<"v">>], 1, 33554437, hex(Huge)}
        )
    end).

limits_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, b BLOB)"),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES ('a', zeroblob(33554432))"),
        Path = filename:join(Dir, "seg"),
        {error, _} = export(Db, <<"1">>, [], Path),
        false = filelib:is_file(Path),
        ok = esqlite3:exec(Db, "DELETE FROM t"),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES ('a', zeroblob(100))"),
        {error, _} = 'albedo@transfer@codec':export(
            table(<<"t">>, <<"1">>), <<"owner">>, Db, [], <<"/w">>, [], Path, 100
        ),
        false = filelib:is_file(Path),
        {error, _} = export(Db, <<"1">>, [], Path, <<"t; DROP TABLE t">>),
        {error, _} = export(Db, <<"1">>, [], Path, <<"t\n">>),
        ok = file:write_file(Path, <<"keep">>),
        {error, _} = export(Db, <<"1">>, [], Path),
        {ok, <<"keep">>} = file:read_file(Path)
    end).

images_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE images (hash TEXT, data BLOB)"),
        ok = esqlite3:exec(
            Db, "INSERT INTO images VALUES ('h1', x'01'), ('h2', x'02'), ('h3', x'03')"
        ),
        Path = filename:join(Dir, "seg"),
        {ok, {segment, _, _, _, _, 2, _, _}} = 'albedo@transfer@codec':export(
            table(<<"images">>, <<"hash IN (SELECT hash FROM transfer_images)">>),
            <<"owner">>,
            Db,
            [],
            <<"/w">>,
            [<<"h1">>, <<"h3">>],
            Path,
            1 bsl 40
        )
    end).

insert_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(
            Db,
            "CREATE TABLE parent (id TEXT PRIMARY KEY);"
            "CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, seq INTEGER, ws TEXT, body TEXT,"
            " sender TEXT REFERENCES parent(id) ON DELETE SET NULL);"
            "PRAGMA foreign_keys=ON; INSERT INTO parent VALUES ('kept'), ('gone')"
        ),
        ok = esqlite3:exec(
            Db,
            "INSERT INTO t(id,seq,ws,body,sender) VALUES"
            " (1, 7, '/src', 'at 7', 'kept'), (2, 0, '/src/sub', 'none', 'gone'),"
            " (3, NULL, '/srcx', 'other', NULL)"
        ),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"1">>, [], Path),
        ok = esqlite3:exec(Db, "DELETE FROM t; DELETE FROM parent WHERE id='gone'"),
        Rewrite = fun
            (<<"at ", N/binary>>) ->
                {ok, <<"at ", (integer_to_binary(binary_to_integer(N) + 100))/binary>>};
            (Other) ->
                {ok, Other}
        end,
        Changes =
            {changes, [{<<"id">>, 10}, {<<"seq">>, 100}], [{<<"body">>, Rewrite}], [<<"ws">>],
                <<"/src">>, <<"/dst">>},
        %% One row per batch: the cursor carries the byte position between them.
        {ok, C1} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, false, {cursor, 0, 0}, 1, 1 bsl 20
        ),
        {cursor, 1, _} = C1,
        {ok, C2} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, false, C1, 1, 1 bsl 20
        ),
        {ok, {cursor, 3, _} = C3} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, false, C2, 1, 1 bsl 20
        ),
        {ok, C3} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, false, C3, 1, 1 bsl 20
        ),
        Rows = [
            [11, 107, <<"/dst">>, <<"at 107">>, <<"kept">>],
            [12, 0, <<"/dst/sub">>, <<"none">>, undefined],
            [13, undefined, <<"/srcx">>, <<"other">>, undefined]
        ],
        Rows = select(Db, "SELECT id,seq,ws,body,sender FROM t ORDER BY id"),
        %% A row already here is an error, unless the table keeps what it has.
        {error, Message} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, false, {cursor, 0, 0}, 1, 1 bsl 20
        ),
        {match, _} = re:run(Message, "^t: "),
        {ok, _} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Changes, true, {cursor, 0, 0}, 10, 1 bsl 20
        ),
        Rows = select(Db, "SELECT id,seq,ws,body,sender FROM t ORDER BY id"),
        Overflow = setelement(2, Changes, [{<<"id">>, 9223372036854775807}]),
        ok = esqlite3:exec(Db, "DELETE FROM t"),
        {error, _} = 'albedo@transfer@codec':insert(
            Db, Path, Segment, Overflow, false, {cursor, 0, 0}, 10, 1 bsl 20
        )
    end).

survey_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(
            Db, "CREATE TABLE t (id INTEGER PRIMARY KEY, op TEXT UNIQUE, seq INTEGER)"
        ),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES (1, 'a', 4), (2, 'b', 9)"),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"1">>, [], Path),
        Changes = {changes, [{<<"id">>, 0}, {<<"seq">>, 0}], [], [], <<"/w">>, <<"/w">>},
        %% Shifted keys never collide; the unshifted unique `op` does.
        {ok, {[{<<"id">>, 2}, {<<"seq">>, 9}], true}} =
            'albedo@transfer@codec':survey(Db, Path, Segment, Changes, true),
        {ok, {_, false}} = 'albedo@transfer@codec':survey(Db, Path, Segment, Changes, false),
        ok = esqlite3:exec(Db, "DELETE FROM t"),
        {ok, {_, false}} = 'albedo@transfer@codec':survey(Db, Path, Segment, Changes, true)
    end).

discard_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(
            Db, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); CREATE TABLE n (a TEXT, b TEXT)"
        ),
        ok = esqlite3:exec(
            Db,
            "INSERT INTO t VALUES (1, 'x'), (2, 'y'); INSERT INTO n VALUES ('p', NULL), ('q', 'r')"
        ),
        Keyed = filename:join(Dir, "keyed"),
        Bare = filename:join(Dir, "bare"),
        {ok, T} = export(Db, <<"1">>, [], Keyed),
        {ok, N} = export(Db, <<"1">>, [], Bare, <<"n">>),
        Shift = {changes, [{<<"id">>, 5}], [], [], <<"/w">>, <<"/w">>},
        Same = {changes, [], [], [], <<"/w">>, <<"/w">>},
        {ok, _} = 'albedo@transfer@codec':insert(
            Db, Keyed, T, Shift, false, {cursor, 0, 0}, 10, 1 bsl 20
        ),
        {ok, _} = 'albedo@transfer@codec':insert(
            Db, Bare, N, Same, false, {cursor, 0, 0}, 10, 1 bsl 20
        ),
        {ok, {cursor, 2, _}} = 'albedo@transfer@codec':discard(
            Db, Keyed, T, Shift, {cursor, 0, 0}, 10, 1 bsl 20
        ),
        [[1], [2]] = select(Db, "SELECT id FROM t ORDER BY id"),
        %% Without a key, one row equal in every column, NULLs included, goes.
        {ok, _} = 'albedo@transfer@codec':discard(Db, Bare, N, Same, {cursor, 0, 0}, 10, 1 bsl 20),
        [[<<"p">>], [<<"q">>]] = select(Db, "SELECT a FROM n ORDER BY a")
    end).

select(Db, Sql) ->
    {ok, Stmt} = esqlite3:prepare(Db, Sql),
    esqlite3:fetchall(Stmt).

export(Db, Filter, Sessions, Path) -> export(Db, Filter, Sessions, Path, <<"t">>).
export(Db, Filter, Sessions, Path, Name) ->
    'albedo@transfer@codec':export(
        table(Name, Filter), <<"owner">>, Db, Sessions, <<"/w">>, [], Path, 1 bsl 40
    ).

table(Name, Filter) -> {table, Name, 1, Filter, []}.

manifest(Rows, Bin, Digest) ->
    {segment, <<"owner">>, <<"t">>, 1, [<<"v">>], Rows, byte_size(Bin), Digest}.

frame(Cells) ->
    Row = iolist_to_binary(Cells),
    <<(byte_size(Row)):32, Row/binary>>.

hex(Bin) -> binary:encode_hex(crypto:hash(sha256, Bin), lowercase).

read_all(Path, Offset, Acc) ->
    case 'albedo@transfer@codec':read_chunk(Path, Offset) of
        {ok, <<>>} ->
            iolist_to_binary(lists:reverse(Acc));
        {ok, Chunk} when byte_size(Chunk) =< ?CHUNK ->
            read_all(Path, Offset + byte_size(Chunk), [Chunk | Acc])
    end.

fixture(Fun) ->
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "transfer-codec-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = file:make_dir(Dir),
    {ok, Db} = esqlite3:open(":memory:"),
    try
        Fun(Db, Dir)
    after
        esqlite3:close(Db),
        file:del_dir_r(Dir)
    end.
