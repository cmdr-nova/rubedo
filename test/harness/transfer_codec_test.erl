%% Checks the transfer wire format at byte level: framing, hash and type
%% violations an export never writes, which E2E cannot produce on purpose.
-module(transfer_codec_test).
-export([roundtrip_test/0, scope_test/0, empty_test/0, chunked_test/0,
         malformed_test/0, limits_test/0]).

-define(CHUNK, 524288).

roundtrip_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, v)"),
        Rows = [{"NULL", <<0>>}, {"-9223372036854775808", <<1, 16#8000000000000000:64>>},
                {"1.5", <<2, 1.5:64/float>>},
                {"'h\xc3\xa9'", <<3, 3:32, "h", 16#c3, 16#a9>>},
                {"x'00ff'", <<4, 2:32, 0, 255>>}],
        lists:foreach(fun({Value, _}) ->
            ok = esqlite3:exec(Db, ["INSERT INTO t VALUES ('a', ", Value, ")"])
        end, Rows),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"session_id IN (SELECT id FROM transfer_scope)">>, [<<"a">>], Path),
        {segment, <<"owner">>, <<"t">>, 1, [<<"session_id">>, <<"v">>], 5, Bytes, Digest} = Segment,
        Expected = iolist_to_binary([frame([<<3, 1:32, "a">>, Cell]) || {_, Cell} <- Rows]),
        Bytes = byte_size(Expected),
        Digest = hex(Expected),
        {ok, Expected} = file:read_file(Path),
        {ok, nil} = albedo_transfer_codec:verify(Path, Segment)
    end).

scope_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, ws TEXT)"),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES ('a', '/x'), ('b', '/w'), ('c', '/x'), ('a''); --', '/x')"),
        Filter = <<"session_id IN (SELECT id FROM transfer_scope) OR ws = (SELECT path FROM transfer_workspace)">>,
        Path = filename:join(Dir, "seg"),
        {ok, {segment, _, _, _, _, 2, _, _}} = albedo_transfer_codec:export(
            table(<<"t">>, Filter), <<"owner">>, Db, [<<"a">>], <<"/w">>, Path, 1 bsl 40),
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
        {ok, nil} = albedo_transfer_codec:verify(Path, Segment),
        {ok, <<>>} = albedo_transfer_codec:read_chunk(Path, 0)
    end).

chunked_test() ->
    fixture(fun(Db, Dir) ->
        ok = esqlite3:exec(Db, "CREATE TABLE t (session_id TEXT, b BLOB)"),
        ok = esqlite3:exec(Db, "INSERT INTO t VALUES ('a', randomblob(1500000)), ('a', randomblob(700000))"),
        Path = filename:join(Dir, "seg"),
        {ok, Segment} = export(Db, <<"1">>, [], Path),
        {segment, _, _, _, _, 2, Bytes, _} = Segment,
        {ok, nil} = albedo_transfer_codec:verify(Path, Segment),
        {ok, First} = albedo_transfer_codec:read_chunk(Path, 0),
        ?CHUNK = byte_size(First),
        {ok, Whole} = file:read_file(Path),
        Whole = read_all(Path, 0, []),
        Bytes = byte_size(Whole),
        {ok, <<>>} = albedo_transfer_codec:read_chunk(Path, Bytes),
        {error, _} = albedo_transfer_codec:read_chunk(Path, -1)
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
            {frame([<<1, 1:32>>]), 1}],
        Path = filename:join(Dir, "seg"),
        lists:foreach(fun({Bin, Rows}) ->
            ok = file:write_file(Path, Bin),
            {error, _} = albedo_transfer_codec:verify(Path, manifest(Rows, Bin, hex(Bin)))
        end, Cases),
        ok = file:write_file(Path, Good),
        {ok, nil} = albedo_transfer_codec:verify(Path, manifest(1, Good, hex(Good))),
        {error, _} = albedo_transfer_codec:verify(Path, manifest(1, Good, hex(<<"other">>))),
        Huge = <<33554433:32>>,
        ok = file:write_file(Path, Huge),
        {error, _} = albedo_transfer_codec:verify(Path, {segment, <<"owner">>, <<"t">>, 1, [<<"v">>], 1, 33554437, hex(Huge)})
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
        {error, _} = albedo_transfer_codec:export(table(<<"t">>, <<"1">>), <<"owner">>, Db, [], <<"/w">>, Path, 100),
        false = filelib:is_file(Path),
        {error, _} = export(Db, <<"1">>, [], Path, <<"t; DROP TABLE t">>),
        {error, _} = export(Db, <<"1">>, [], Path, <<"t\n">>),
        ok = file:write_file(Path, <<"keep">>),
        {error, _} = export(Db, <<"1">>, [], Path),
        {ok, <<"keep">>} = file:read_file(Path)
    end).

export(Db, Filter, Sessions, Path) -> export(Db, Filter, Sessions, Path, <<"t">>).
export(Db, Filter, Sessions, Path, Name) ->
    albedo_transfer_codec:export(table(Name, Filter), <<"owner">>, Db, Sessions, <<"/w">>, Path, 1 bsl 40).

table(Name, Filter) -> {table, Name, 1, Filter, []}.

manifest(Rows, Bin, Digest) ->
    {segment, <<"owner">>, <<"t">>, 1, [<<"v">>], Rows, byte_size(Bin), Digest}.

frame(Cells) ->
    Row = iolist_to_binary(Cells),
    <<(byte_size(Row)):32, Row/binary>>.

hex(Bin) -> binary:encode_hex(crypto:hash(sha256, Bin), lowercase).

read_all(Path, Offset, Acc) ->
    case albedo_transfer_codec:read_chunk(Path, Offset) of
        {ok, <<>>} -> iolist_to_binary(lists:reverse(Acc));
        {ok, Chunk} when byte_size(Chunk) =< ?CHUNK ->
            read_all(Path, Offset + byte_size(Chunk), [Chunk | Acc])
    end.

fixture(Fun) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"),
        "transfer-codec-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    {ok, Db} = esqlite3:open(":memory:"),
    try Fun(Db, Dir)
    after
        esqlite3:close(Db),
        file:del_dir_r(Dir)
    end.
