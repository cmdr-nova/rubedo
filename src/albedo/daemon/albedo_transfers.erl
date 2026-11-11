%% Transfer staging on disk: bounded copies, digests, resumable appends and free space.
-module(albedo_transfers).
-export([
    regular_files/1,
    is_regular/1,
    copy_file/3,
    write_file/2,
    digest/1,
    append_at/4,
    file_size/1,
    free_bytes/1,
    identity/1,
    remove_tree/1,
    ensure_dir/1,
    rename/2,
    tree_bytes/1,
    private/1,
    install_file/2,
    run_once/2
]).
-include_lib("kernel/include/file.hrl").

-define(chunk, 524288).

regular_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            {ok,
                lists:sort([
                    unicode:characters_to_binary(N)
                 || N <- Names,
                    is_regular(filename:join(Dir, N))
                ])};
        {error, enoent} ->
            {ok, []};
        {error, Reason} ->
            {error, reason(Dir, Reason)}
    end.

is_regular(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular}} -> true;
        _ -> false
    end.

%% Copies `Source` to a new file `Target`, hashing as it goes. Answers {Bytes, Digest}.
copy_file(Source, Target, MaxBytes) ->
    case file:open(Source, [read, raw, binary]) of
        {ok, In} ->
            try
                case file:open(Target, [write, exclusive, raw, binary]) of
                    {ok, Out} ->
                        ok = file:change_mode(Target, 8#600),
                        Result =
                            try
                                copy(In, Out, crypto:hash_init(sha256), 0, MaxBytes)
                            after
                                file:close(Out)
                            end,
                        case Result of
                            {ok, _} ->
                                Result;
                            _ ->
                                file:delete(Target),
                                Result
                        end;
                    {error, Reason} ->
                        {error, reason(Target, Reason)}
                end
            after
                file:close(In)
            end;
        {error, Reason} ->
            {error, reason(Source, Reason)}
    end.

copy(In, Out, Hash, Bytes, Max) ->
    case file:read(In, ?chunk) of
        eof ->
            ok = file:sync(Out),
            {ok, {Bytes, hex(crypto:hash_final(Hash))}};
        {ok, Data} when Bytes + byte_size(Data) > Max ->
            {error, <<"file is larger than its transfer allows">>};
        {ok, Data} ->
            case file:write(Out, Data) of
                ok -> copy(In, Out, crypto:hash_update(Hash, Data), Bytes + byte_size(Data), Max);
                {error, Reason} -> {error, reason(<<"transfer file">>, Reason)}
            end;
        {error, Reason} ->
            {error, reason(<<"transfer file">>, Reason)}
    end.

write_file(Target, Bytes) ->
    case file:open(Target, [write, exclusive, raw, binary]) of
        {ok, Out} ->
            try
                ok = file:change_mode(Target, 8#600),
                ok = file:write(Out, Bytes),
                ok = file:sync(Out),
                {ok, {byte_size(Bytes), hex(crypto:hash(sha256, Bytes))}}
            after
                file:close(Out)
            end;
        {error, Reason} ->
            {error, reason(Target, Reason)}
    end.

digest(Path) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, In} ->
            try
                {ok, hash(In, crypto:hash_init(sha256))}
            after
                file:close(In)
            end;
        {error, Reason} ->
            {error, reason(Path, Reason)}
    end.

hash(In, Hash) ->
    case file:read(In, ?chunk) of
        eof -> hex(crypto:hash_final(Hash));
        {ok, Data} -> hash(In, crypto:hash_update(Hash, Data))
    end.

%% Writes `Bytes` at `Offset` of a partial file no longer than `Limit`. A
%% repeat of bytes already there is accepted; a gap or different bytes are not.
append_at(Path, Offset, Bytes, Limit) ->
    Size =
        case file:read_file_info(Path) of
            {ok, #file_info{size = S}} -> S;
            {error, enoent} -> 0
        end,
    End = Offset + byte_size(Bytes),
    if
        Offset < 0 ->
            {error, <<"offset is negative">>};
        End > Limit ->
            {error, <<"chunk runs past the segment's length">>};
        Offset > Size ->
            {error, <<"chunk leaves a gap; resume at ", (integer_to_binary(Size))/binary>>};
        End =< Size ->
            {ok, Fd} = file:open(Path, [read, raw, binary]),
            Held =
                try
                    file:pread(Fd, Offset, byte_size(Bytes))
                after
                    file:close(Fd)
                end,
            case Held of
                {ok, Bytes} -> {ok, Size};
                _ when Bytes =:= <<>> -> {ok, Size};
                _ -> {error, <<"chunk differs from bytes already received">>}
            end;
        true ->
            {ok, Fd} = file:open(Path, [read, write, raw, binary]),
            Offset =:= 0 andalso file:change_mode(Path, 8#600),
            try
                ok = file:pwrite(Fd, Offset, Bytes),
                ok = file:datasync(Fd),
                {ok, End}
            after
                file:close(Fd)
            end
    end.

file_size(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{size = S}} -> S;
        _ -> 0
    end.

tree_bytes(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> lists:sum([file_size(filename:join(Dir, N)) || N <- Names]);
        _ -> 0
    end.

%% Free bytes on the filesystem holding `Path`, from df's POSIX output.
free_bytes(Path) ->
    case os:find_executable("df") of
        false ->
            {error, <<"df is not on PATH">>};
        Df ->
            Port = open_port(
                {spawn_executable, Df},
                [{args, ["-Pk", Path]}, exit_status, binary, stderr_to_stdout]
            ),
            case collect(Port, <<>>) of
                {0, Output} ->
                    case binary:split(Output, <<"\n">>, [global, trim_all]) of
                        [_, Line | _] ->
                            case string:lexemes(Line, " ") of
                                [_, _, _, Available | _] ->
                                    {ok, binary_to_integer(Available) * 1024};
                                _ ->
                                    {error, <<"df answered an unexpected line">>}
                            end;
                        _ ->
                            {error, <<"df answered nothing">>}
                    end;
                {_, Output} ->
                    {error, string:trim(Output)}
            end
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect(Port, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, Status}} -> {Status, Acc}
    after 10000 ->
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
        {1, <<"df did not answer">>}
    end.

%% This home's durable identity, made once. Two first callers at once each
%% write their own candidate and link it into place; the one that loses
%% reads the winner's.
identity(Home) ->
    Path = filename:join(Home, <<"identity">>),
    case file:read_file(Path) of
        {ok, Id} ->
            {ok, string:trim(Id)};
        {error, enoent} ->
            Id = hex(crypto:strong_rand_bytes(16)),
            Partial = <<Path/binary, ".", Id/binary>>,
            ok = file:write_file(Partial, Id, [sync]),
            Linked = file:make_link(Partial, Path),
            _ = file:delete(Partial),
            case Linked of
                ok -> {ok, Id};
                {error, eexist} -> identity(Home);
                {error, Reason} -> {error, reason(Path, Reason)}
            end;
        {error, Reason} ->
            {error, reason(Path, Reason)}
    end.

remove_tree(Path) ->
    case file:del_dir_r(Path) of
        ok -> {ok, nil};
        {error, enoent} -> {ok, nil};
        {error, Reason} -> {error, reason(Path, Reason)}
    end.

%% Staging holds session rows and secrets: every directory is the owner's alone.
ensure_dir(Path) ->
    case filelib:ensure_path(Path) of
        ok ->
            private_dirs(Path),
            {ok, nil};
        {error, Reason} ->
            {error, reason(Path, Reason)}
    end.

private_dirs(Path) ->
    Parent = filename:dirname(Path),
    ok = file:change_mode(Path, 8#700),
    case filename:basename(Path) of
        <<"transfers">> -> ok;
        _ when Parent =:= Path -> ok;
        _ -> private_dirs(Parent)
    end.

private(Path) ->
    case file:change_mode(Path, 8#600) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason(Path, Reason)}
    end.

rename(From, To) ->
    case file:rename(From, To) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason(From, Reason)}
    end.

hex(Bytes) -> binary:encode_hex(Bytes, lowercase).

reason(Path, Reason) ->
    iolist_to_binary([Path, <<": ">>, atom_to_binary(Reason)]).

%% Copies `From` to `To` through a temporary name, unless `To` already exists:
%% an install that resumes after a crash repeats nothing it finished.
install_file(From, To) ->
    case is_regular(To) of
        true ->
            {ok, nil};
        false ->
            Partial = <<To/binary, ".part">>,
            _ = file:delete(Partial),
            case filelib:ensure_dir(To) of
                ok ->
                    case copy_file(From, Partial, 9223372036854775807) of
                        {ok, _} -> rename(Partial, To);
                        {error, _} = Failed -> Failed
                    end;
                {error, Reason} ->
                    {error, reason(To, Reason)}
            end
    end.

%% Runs `Work` in a new process unless one already runs for `Key`. Answers
%% whether this call started it. A call that finds one running wakes it: the
%% worker runs `Work` again once it returns, so a wake that lands after the
%% worker's last read is not lost. The worker leaves the name before it looks
%% for wakes, and a wake it never saw (it exited between the caller's look-up
%% and send) is re-run by the caller's watcher.
run_once(Key, Work) ->
    Parent = self(),
    Pid = spawn(fun() ->
        receive
            {Parent, go} -> worker(Key, Work);
            {Parent, stop} -> ok
        end
    end),
    case global:register_name({albedo_transfer, Key}, Pid) of
        yes ->
            Pid ! {Parent, go},
            true;
        no ->
            Pid ! {Parent, stop},
            wake(Key, Work),
            false
    end.

worker(Key, Work) ->
    Work(),
    global:unregister_name({albedo_transfer, Key}),
    case collect_wakes([]) of
        [] ->
            ok;
        Wakers ->
            case global:register_name({albedo_transfer, Key}, self()) of
                yes ->
                    [W ! {acked, self()} || W <- Wakers],
                    worker(Key, Work);
                no ->
                    [W ! {acked, self()} || W <- Wakers],
                    ok
            end
    end.

collect_wakes(Acc) ->
    receive
        {wake, From} -> collect_wakes([From | Acc])
    after 0 -> Acc
    end.

wake(Key, Work) ->
    spawn(fun() ->
        case global:whereis_name({albedo_transfer, Key}) of
            undefined ->
                run_once(Key, Work);
            Worker ->
                Monitor = erlang:monitor(process, Worker),
                Worker ! {wake, self()},
                receive
                    {acked, Worker} -> erlang:demonitor(Monitor, [flush]);
                    {'DOWN', Monitor, process, Worker, _} -> run_once(Key, Work)
                end
        end
    end),
    ok.
