-module(albedo_similarity).
-export([at_least/3]).

%% Whether difflib.SequenceMatcher(None, A, B).ratio() >= Threshold, over
%% Unicode scalars with autojunk on, as Python computes it. The cheap upper
%% bounds (real_quick_ratio, quick_ratio) answer first, as get_close_matches
%% does, so dissimilar code never pays for the full match.
at_least(A0, B0, Threshold) ->
    A = unicode:characters_to_list(A0),
    B = unicode:characters_to_list(B0),
    LA = length(A),
    LB = length(B),
    Total = LA + LB,
    Bound = fun(Matches) -> Total =:= 0 orelse 2.0 * Matches / Total >= Threshold end,
    Bound(min(LA, LB)) andalso Bound(common(A, B)) andalso
        Bound(matched(list_to_tuple(A), list_to_tuple(B), LA, LB)).

%% The size of the multiset intersection of A and B.
common(A, B) ->
    Counts = lists:foldl(fun(C, M) -> maps:update_with(C, fun(N) -> N + 1 end, 1, M) end, #{}, B),
    {_, Shared} = lists:foldl(
        fun(C, {M, N}) ->
            case maps:get(C, M, 0) of
                0 -> {M, N};
                K -> {M#{C := K - 1}, N + 1}
            end
        end,
        {Counts, 0},
        A
    ),
    Shared.

%% The total size of the matching blocks (get_matching_blocks).
matched(A, B, LA, LB) ->
    blocks(A, B, index(B, LB), [{0, LA, 0, LB}], 0).

%% b2j: each element of B to its ascending positions, without the popular
%% ones once B has 200 or more elements (autojunk).
index(B, LB) ->
    Positions = lists:foldl(
        fun(J, M) -> maps:update_with(element(J + 1, B), fun(Js) -> [J | Js] end, [J], M) end,
        #{},
        lists:seq(LB - 1, 0, -1)
    ),
    case LB >= 200 of
        false ->
            Positions;
        true ->
            Popular = LB div 100 + 1,
            maps:filter(fun(_, Js) -> length(Js) =< Popular end, Positions)
    end.

blocks(_, _, _, [], Sum) ->
    Sum;
blocks(A, B, B2J, [{Alo, Ahi, Blo, Bhi} | Queue], Sum) ->
    case longest(A, B, B2J, Alo, Ahi, Blo, Bhi) of
        {_, _, 0} ->
            blocks(A, B, B2J, Queue, Sum);
        {I, J, K} ->
            Left = [{Alo, I, Blo, J} || Alo < I, Blo < J],
            Right = [{I + K, Ahi, J + K, Bhi} || I + K < Ahi, J + K < Bhi],
            blocks(A, B, B2J, Left ++ Right ++ Queue, Sum + K)
    end.

%% find_longest_match without an isjunk function: the longest run among
%% non-popular elements, then extended over equal neighbours of any kind.
longest(A, B, B2J, Alo, Ahi, Blo, Bhi) ->
    {I, J, K} = scan(A, B2J, Alo, Ahi, Blo, Bhi, #{}, {Alo, Blo, 0}),
    {I1, J1, K1} = back(A, B, Alo, Blo, I, J, K),
    {I1, J1, forward(A, B, Ahi, Bhi, I1, J1, K1)}.

scan(_, _, I, Ahi, _, _, _, Best) when I >= Ahi -> Best;
scan(A, B2J, I, Ahi, Blo, Bhi, Lengths, Best) ->
    {Next, Best1} = row(maps:get(element(I + 1, A), B2J, []), I, Blo, Bhi, Lengths, #{}, Best),
    scan(A, B2J, I + 1, Ahi, Blo, Bhi, Next, Best1).

row([], _, _, _, _, Next, Best) ->
    {Next, Best};
row([J | _], _, _, Bhi, _, Next, Best) when J >= Bhi -> {Next, Best};
row([J | Js], I, Blo, Bhi, Lengths, Next, Best) when J < Blo ->
    row(Js, I, Blo, Bhi, Lengths, Next, Best);
row([J | Js], I, Blo, Bhi, Lengths, Next, {_, _, Size} = Best) ->
    K = maps:get(J - 1, Lengths, 0) + 1,
    Best1 =
        case K > Size of
            true -> {I - K + 1, J - K + 1, K};
            false -> Best
        end,
    row(Js, I, Blo, Bhi, Lengths, Next#{J => K}, Best1).

back(A, B, Alo, Blo, I, J, K) when I > Alo, J > Blo ->
    case element(I, A) =:= element(J, B) of
        true -> back(A, B, Alo, Blo, I - 1, J - 1, K + 1);
        false -> {I, J, K}
    end;
back(_, _, _, _, I, J, K) ->
    {I, J, K}.

forward(A, B, Ahi, Bhi, I, J, K) when I + K < Ahi, J + K < Bhi ->
    case element(I + K + 1, A) =:= element(J + K + 1, B) of
        true -> forward(A, B, Ahi, Bhi, I, J, K + 1);
        false -> K
    end;
forward(_, _, _, _, _, _, K) ->
    K.
