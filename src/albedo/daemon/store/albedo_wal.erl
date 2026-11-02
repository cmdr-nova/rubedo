%% WAL progress from SQLite's wal-index header, and a sync of the WAL file.
-module(albedo_wal).
-export([progress/1, sync/1]).

%% {Change, MxFrame, Backfilled, PageSize} from the first wal-index header
%% copy (iChange at 8, szPage at 14, mxFrame at 16) and the checkpoint info
%% after both copies (nBackfill at 96). The header is in native byte order.
progress(Shm) ->
    case file:open(Shm, [read, raw, binary]) of
        {ok, Fd} ->
            Read = file:pread(Fd, 0, 100),
            _ = file:close(Fd),
            case Read of
                {ok, <<_:8/binary, Change:32/native, _:2/binary, Page:16/native,
                       Frames:32/native, _:76/binary,
                       Backfilled:32/native, _/binary>>} ->
                    {ok, {Change, Frames, Backfilled, page_bytes(Page)}};
                _ -> {error, nil}
            end;
        {error, _} -> {error, nil}
    end.

%% szPage stores 65536 as 1.
page_bytes(1) -> 65536;
page_bytes(Page) -> Page.

sync(Wal) ->
    case file:open(Wal, [read, raw]) of
        {ok, Fd} ->
            Result = file:sync(Fd),
            _ = file:close(Fd),
            case Result of
                ok -> {ok, nil};
                {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
            end;
        {error, enoent} -> {ok, nil};
        {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.
