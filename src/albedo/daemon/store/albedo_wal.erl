%% How far the current WAL cycle has run, read from the -wal file alone.
%% Never open the -shm file here: closing a descriptor of it drops every
%% POSIX lock this process's SQLite connections hold on it.
-module(albedo_wal).
-export([frames/1]).

%% {ok, {Salt, Frames, PageSize}}: the header's salt names the cycle, and
%% Frames is how many frames carry it. A restarted WAL overwrites from the
%% start, so a cycle's frames are a prefix: binary search finds its end
%% reading one frame header per step.
frames(Wal) ->
    case file:open(Wal, [read, raw, binary]) of
        {ok, Fd} ->
            Result =
                try
                    count(Fd)
                after
                    file:close(Fd)
                end,
            Result;
        {error, _} ->
            {error, nil}
    end.

count(Fd) ->
    case file:pread(Fd, 0, 32) of
        {ok, <<_:8/binary, Page:32/big, _:4/binary, Salt:8/binary, _/binary>>} when Page > 0 ->
            {ok, Size} = file:position(Fd, eof),
            Frame = 24 + Page,
            Max = max(0, (Size - 32) div Frame),
            {ok, {Salt, last(Fd, Salt, Frame, 0, Max), Page}};
        _ ->
            {error, nil}
    end.

%% Frames 0..Lo-1 carry Salt; find how many of 0..Hi-1 do.
last(_, _, _, Lo, Hi) when Lo >= Hi -> Lo;
last(Fd, Salt, Frame, Lo, Hi) ->
    Mid = (Lo + Hi) div 2,
    case file:pread(Fd, 32 + Mid * Frame + 8, 8) of
        {ok, Salt} -> last(Fd, Salt, Frame, Mid + 1, Hi);
        _ -> last(Fd, Salt, Frame, Lo, Mid)
    end.
