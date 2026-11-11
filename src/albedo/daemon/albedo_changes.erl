%% The process and file half of albedo/daemon/changes: commands whose exit
%% status, timeout and stdout cap the caller tells apart, a patch split into
%% its per-file sections, and the bounded reads of untracked files.
-module(albedo_changes).

-export([run_all/4, sections/1, first_line/1, read_heads/3]).

-include_lib("kernel/include/file.hrl").

%% Each command (an argv) run at Cwd side by side, answered in order.
run_all(Commands, Cwd, TimeoutMs, Cap) ->
    Parent = self(),
    Refs = [
        begin
            Ref = make_ref(),
            spawn_link(fun() ->
                Parent ! {Ref, run(Program, Args, Cwd, TimeoutMs, Cap)}
            end),
            Ref
        end
     || [Program | Args] <- Commands
    ],
    [
        receive
            {Ref, Result} -> Result
        end
     || Ref <- Refs
    ].

%% The gleam Ran: {ran, Status, Stdout, Truncated} once the program exited
%% before the deadline, stdout kept up to Cap bytes; else missing or
%% timed_out. Stderr is dropped: a missing upstream candidate fails on every
%% poll, and the daemon log is no place for that.
run(Program, Args, Cwd, TimeoutMs, Cap) ->
    case {os:find_executable(unicode:characters_to_list(Program)), os:find_executable("sh")} of
        {false, _} ->
            {error, missing};
        {_, false} ->
            {error, missing};
        {Exe, Sh} ->
            Quiet = [
                <<"-c">>,
                <<"exec \"$0\" \"$@\" 2>/dev/null">>,
                unicode:characters_to_binary(Exe)
                | Args
            ],
            try
                open_port(
                    {spawn_executable, Sh},
                    [
                        {args, Quiet},
                        {cd, Cwd},
                        exit_status,
                        binary,
                        hide,
                        {env, albedo_usage_core:command_env()}
                    ]
                )
            of
                Port ->
                    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
                    drain(Port, [], 0, Cap, Deadline)
            catch
                error:_ -> {error, missing}
            end
    end.

drain(Port, Acc, Size, Cap, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when Size >= Cap ->
            drain(Port, Acc, Size + byte_size(Data), Cap, Deadline);
        {Port, {data, Data}} ->
            drain(Port, [Data | Acc], Size + byte_size(Data), Cap, Deadline);
        {Port, {exit_status, Status}} ->
            Bytes = iolist_to_binary(lists:reverse(Acc)),
            Kept = binary:part(Bytes, 0, min(Cap, byte_size(Bytes))),
            {ok, {ran, Status, Kept, Size > Cap}}
    after Remaining ->
        albedo_usage_core:kill(Port),
        {error, timed_out}
    end.

%% A git-format patch as the gleam Section list: each file's text from its
%% `diff --git` line, its header lines (up to the first hunk or binary
%% marker), the lines it adds and removes, and whether it is binary. A
%% section cut short by a stdout cap is the last one.
sections(Patch) ->
    Starts =
        [0 || binary:longest_common_prefix([Patch, <<"diff --git ">>]) =:= 11] ++
            [At + 1 || {At, _} <- binary:matches(Patch, <<"\ndiff --git ">>)],
    case Starts of
        [] ->
            [];
        [_ | Later] ->
            Ends = Later ++ [byte_size(Patch)],
            [
                section(binary:part(Patch, Start, End - Start))
             || {Start, End} <- lists:zip(Starts, Ends)
            ]
    end.

section(Text) ->
    Lines = binary:split(Text, <<"\n">>, [global]),
    {Header, Body} = lists:splitwith(fun(Line) -> not body_start(Line) end, Lines),
    Binary = lists:any(fun(Line) -> binary_marker(Line) end, Body),
    {Added, Removed} = lists:foldl(
        fun count/2,
        {0, 0},
        [Line || Line <- Body, not binary_marker(Line)]
    ),
    {section, iolist_to_binary(lists:join(<<"\n">>, Header)), Text, Added, Removed, Binary}.

first_line(Bytes) -> hd(binary:split(Bytes, <<"\n">>)).

body_start(<<"@@ ", _/binary>>) -> true;
body_start(Line) -> binary_marker(Line).

binary_marker(<<"Binary files ", _/binary>>) -> true;
binary_marker(<<"GIT binary patch", _/binary>>) -> true;
binary_marker(_) -> false.

count(<<"+", _/binary>>, {Added, Removed}) -> {Added + 1, Removed};
count(<<"-", _/binary>>, {Added, Removed}) -> {Added, Removed + 1};
count(_, Counts) -> Counts.

%% The gleam Head for each path under Root: its size, line count and first
%% bytes. A file within HeadLimit is read whole while the heads read so far
%% stay within Budget; any other file gives its first 8000 bytes, enough to
%% tell binary content. Lines are counted only up to ?COUNTED bytes.
-define(COUNTED, 67108864).
-define(SNIFF, 8000).

read_heads(Root, Paths, {HeadLimit, Budget}) ->
    {Heads, _} = lists:mapfoldl(
        fun(Path, Left) -> head(filename:join(Root, Path), HeadLimit, Left) end,
        Budget,
        Paths
    ),
    Heads.

head(Path, HeadLimit, Left) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, size = Size}} ->
            Whole = Size =< HeadLimit andalso Size =< Left,
            Want =
                case Whole of
                    true -> Size;
                    false -> min(Size, ?SNIFF)
                end,
            case lines(Path, Size, Want) of
                {ok, Lines, Bytes} ->
                    Spent =
                        case Whole of
                            true -> Size;
                            false -> 0
                        end,
                    {{ok, {head, Size, Lines, Bytes}}, Left - Spent};
                error ->
                    {{error, nil}, Left}
            end;
        _ ->
            {{error, nil}, Left}
    end.

lines(Path, Size, Want) ->
    case file:open(Path, [read, raw, binary, {read_ahead, 65536}]) of
        {ok, Device} ->
            Result =
                case Size =< ?COUNTED of
                    true -> count_lines(Device, Want, 0, <<>>, <<>>);
                    false -> prefix(Device, Want)
                end,
            _ = file:close(Device),
            Result;
        {error, _} ->
            error
    end.

prefix(Device, Want) ->
    case file:read(Device, max(Want, 1)) of
        {ok, Bytes} -> {ok, 0, binary:part(Bytes, 0, min(Want, byte_size(Bytes)))};
        eof -> {ok, 0, <<>>};
        {error, _} -> error
    end.

%% Newlines, plus one for a last line without one.
count_lines(Device, Want, Count, Kept, Last) ->
    case file:read(Device, 1048576) of
        {ok, Chunk} ->
            Keep =
                case byte_size(Kept) < Want of
                    true ->
                        <<Kept/binary,
                            (binary:part(Chunk, 0, min(Want - byte_size(Kept), byte_size(Chunk))))/binary>>;
                    false ->
                        Kept
                end,
            count_lines(
                Device,
                Want,
                Count + length(binary:matches(Chunk, <<"\n">>)),
                Keep,
                binary:part(Chunk, byte_size(Chunk) - 1, 1)
            );
        eof when Last =:= <<>>; Last =:= <<"\n">> -> {ok, Count, Kept};
        eof ->
            {ok, Count + 1, Kept};
        {error, _} ->
            error
    end.
