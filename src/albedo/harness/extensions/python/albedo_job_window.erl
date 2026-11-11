%% Pages of a released kernel's saved job output, for the run routes while no
%% kernel is attached. Mirrors albedo_output.read_window for a finished job
%% (test/harness/job_window_test.py pages one file through both).
-module(albedo_job_window).
-export([read/6, window/6, decode/1, listing/1]).

-define(PREVIEW, 65536).

%% The sidecar a released kernel wrote beside its state, or an empty listing.
listing(StatePath) ->
    case file:read_file(<<StatePath/binary, ".jobs.json">>) of
        {ok, Bytes} -> Bytes;
        {error, _} -> <<"{\"jobs\": []}">>
    end.

%% Spill: the file holding bytes [0, Spilled); Tail: the stored end the file
%% lacks; Offset: none for the page that ends the output. Options are Gleam's.
read(Spill, Spilled, Seen, Tail, Offset, Limit) ->
    window(unwrap(Spill), Spilled, Seen, unwrap(Tail), unwrap(Offset), Limit).

unwrap({some, Value}) -> Value;
unwrap(none) -> undefined.

window(Spill, Spilled, Seen, Tail, Offset, Limit) ->
    try
        TailBytes = tail(Spill, Spilled, Seen, Tail),
        Kept = Seen - byte_size(TailBytes),
        Start0 =
            case Offset of
                undefined -> max(0, Seen - Limit);
                _ -> min(Offset, Seen)
            end,
        End = min(Start0 + Limit, Seen),
        Data0 =
            case Start0 >= Kept of
                true -> binary:part(TailBytes, Start0 - Kept, End - Start0);
                false -> range(Spill, Spilled, Seen, Start0, End - Start0)
            end,
        {Start, Data1} =
            case Offset of
                undefined ->
                    Skip = continuations(Data0, 0),
                    {Start0 + Skip, binary:part(Data0, Skip, byte_size(Data0) - Skip)};
                _ ->
                    {Start0, Data0}
            end,
        Data =
            case Start + byte_size(Data1) =:= Seen of
                true -> Data1;
                false -> binary:part(Data1, 0, whole_characters(Data1))
            end,
        {ok, {Start, Start + byte_size(Data), decode(Data)}}
    catch
        throw:lost -> {error, nil}
    end.

tail(_, _, _, Tail) when is_binary(Tail) -> Tail;
tail(_, _, 0, _) ->
    <<>>;
tail(Spill, Spilled, Seen, _) ->
    Start = max(0, Seen - ?PREVIEW),
    range(Spill, Spilled, Seen, Start, Seen - Start).

range(_, _, _, _, Size) when Size =< 0 -> <<>>;
range(_, _, Seen, Offset, _) when Offset >= Seen -> <<>>;
range(Spill, Spilled, Seen, Offset, Size) ->
    End = min(Offset + Size, Seen),
    case Spill =/= undefined andalso End =< Spilled of
        false ->
            throw(lost);
        true ->
            case file:open(Spill, [read, raw, binary]) of
                {ok, File} ->
                    Read = file:pread(File, Offset, End - Offset),
                    file:close(File),
                    case Read of
                        {ok, Data} when byte_size(Data) =:= End - Offset -> Data;
                        _ -> throw(lost)
                    end;
                _ ->
                    throw(lost)
            end
    end.

continuations(Data, Skip) when Skip < 3, Skip < byte_size(Data) ->
    case binary:at(Data, Skip) band 16#C0 of
        16#80 -> continuations(Data, Skip + 1);
        _ -> Skip
    end;
continuations(_, Skip) ->
    Skip.

%% How many leading bytes end on a character (albedo_output.whole_characters).
whole_characters(Data) -> whole_characters(Data, 1).
whole_characters(Data, Back) when Back =< 4, Back =< byte_size(Data) ->
    Byte = binary:at(Data, byte_size(Data) - Back),
    case Byte band 16#C0 of
        16#80 ->
            whole_characters(Data, Back + 1);
        _ ->
            Size =
                if
                    Byte >= 16#F0 -> 4;
                    Byte >= 16#E0 -> 3;
                    Byte >= 16#C0 -> 2;
                    true -> 1
                end,
            case Back >= Size of
                true -> byte_size(Data);
                false -> byte_size(Data) - Back
            end
    end;
whole_characters(Data, _) ->
    byte_size(Data).

%% UTF-8 with each maximal invalid subpart replaced by U+FFFD, as Python's
%% bytes.decode("utf-8", errors="replace") does.
decode(Data) -> unicode:characters_to_binary(lists:reverse(decode(Data, []))).

decode(<<>>, Acc) -> Acc;
decode(<<C/utf8, Rest/binary>>, Acc) -> decode(Rest, [C | Acc]);
decode(<<Lead, Rest/binary>>, Acc) -> decode(skip(Lead, Rest), [16#FFFD | Acc]).

%% Drop the continuation bytes that still fit Lead's sequence.
skip(Lead, Rest) when Lead >= 16#C2, Lead =< 16#DF -> Rest;
skip(Lead, Rest) when Lead >= 16#E0, Lead =< 16#EF ->
    {Low, High} =
        case Lead of
            16#E0 -> {16#A0, 16#BF};
            16#ED -> {16#80, 16#9F};
            _ -> {16#80, 16#BF}
        end,
    case Rest of
        <<B, More/binary>> when B >= Low, B =< High -> More;
        _ -> Rest
    end;
skip(Lead, Rest) when Lead >= 16#F0, Lead =< 16#F4 ->
    {Low, High} =
        case Lead of
            16#F0 -> {16#90, 16#BF};
            16#F4 -> {16#80, 16#8F};
            _ -> {16#80, 16#BF}
        end,
    case Rest of
        <<B, C, More/binary>> when B >= Low, B =< High, C >= 16#80, C =< 16#BF -> More;
        <<B, More/binary>> when B >= Low, B =< High -> More;
        _ -> Rest
    end;
skip(_, Rest) ->
    Rest.
