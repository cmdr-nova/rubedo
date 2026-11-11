%% Native port lifetime, UTF-8 binary ranges and capture file I/O. Domain
%% state stays in Gleam.
-module(albedo_shell_commands).
-include_lib("kernel/include/file.hrl").
-export([start/4, stop/1, prefix/2, page/3]).
-export([write_at/3, read_at/3, size/1, complete/2, truncate/2, sync/1, link/2, remove/1, entries/1]).

prefix(Text, Bytes) when byte_size(Text) =< Bytes -> Text;
prefix(_, Bytes) when Bytes =< 0 -> <<>>;
prefix(Text, Bytes) -> utf8_prefix(binary:part(Text, 0, Bytes)).

utf8_prefix(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid) -> binary:copy(Valid);
        {incomplete, Valid, _} -> binary:copy(Valid)
    end.

page(Bin, Offset, Limit) when Offset >= 0, Offset =< byte_size(Bin) ->
    Rest = binary:part(Bin, Offset, byte_size(Bin) - Offset),
    case Rest of
        <<Byte, _/binary>> when Byte band 16#C0 =:= 16#80 ->
            {error, <<"invalid_shell_output_range">>};
        _ ->
            {ok, prefix(Rest, Limit)}
    end;
page(_, _, _) ->
    {error, <<"invalid_shell_output_range">>}.

start(Cwd, Command, Receive, Failed) ->
    Owner = self(),
    spawn(fun() ->
        process_flag(trap_exit, true),
        Monitor = erlang:monitor(process, Owner),
        try
            {ok, {Python, Kernel}} = albedo_python:local_paths(),
            Script = filename:join(filename:dirname(Kernel), <<"albedo_user_shell.py">>),
            Port = open_port(
                {spawn_executable, binary_to_list(Python)},
                [
                    binary,
                    {packet, 4},
                    use_stdio,
                    exit_status,
                    hide,
                    {args, ["-u", binary_to_list(Script)]},
                    {env, albedo_python:clean_environment()}
                ]
            ),
            port_command(Port, json:encode(#{cwd => Cwd, command => Command})),
            try
                loop(Port, Monitor, Receive, Failed, false)
            after
                close_port(Port)
            end
        catch
            Class:Reason ->
                Failed(
                    unicode:characters_to_binary(
                        io_lib:format("shell helper ~p: ~p", [Class, Reason])
                    )
                )
        end
    end).

stop(Pid) ->
    Pid ! stop,
    nil.

loop(Port, Monitor, Receive, Failed, Ended) ->
    receive
        {Port, {data, Data}} ->
            %% One bounded frame is outstanding. Acknowledging only after its
            %% storage callback applies backpressure all the way to the child.
            Outcome =
                try
                    Receive(Data)
                catch
                    Class:Error ->
                        {error,
                            unicode:characters_to_binary(
                                io_lib:format("shell capture ~p: ~p", [Class, Error])
                            )}
                end,
            case Outcome of
                {ok, nil} ->
                    IsEnd =
                        case json:decode(Data) of
                            #{<<"type">> := <<"ended">>} -> true;
                            _ -> Ended
                        end,
                    port_command(Port, <<"ack">>),
                    loop(Port, Monitor, Receive, Failed, IsEnd);
                {error, Reason} ->
                    %% Preserve the worker handle until group cleanup finishes.
                    %% Do not persist more frames after any capture failure.
                    port_command(Port, <<"stop">>),
                    port_command(Port, <<"ack">>),
                    drain(Port, Monitor, Failed, Reason)
            end;
        stop ->
            port_command(Port, <<"stop">>),
            loop(Port, Monitor, Receive, Failed, Ended);
        {'DOWN', Monitor, process, _, _} ->
            %% Closing stdin makes the helper terminate its owned group. It is
            %% intentionally not killed: its checked TERM/KILL ladder must finish.
            close_port(Port),
            Failed(<<"session owner stopped">>);
        {Port, {exit_status, Code}} ->
            case Ended of
                true -> ok;
                false -> Failed(<<"shell helper exited: ", (integer_to_binary(Code))/binary>>)
            end;
        {'EXIT', Port, Reason} ->
            case Ended of
                true ->
                    ok;
                false ->
                    Failed(
                        unicode:characters_to_binary(
                            io_lib:format("shell helper port: ~p", [Reason])
                        )
                    )
            end
    end.

close_port(Port) ->
    try
        port_close(Port)
    catch
        error:badarg -> ok
    end.

%% A failed capture still owns the child. Drain/ACK without retaining output
%% until its supervisor exits after the checked process-group termination.
drain(Port, Monitor, Failed, Reason) ->
    receive
        {Port, {data, _}} ->
            port_command(Port, <<"ack">>),
            drain(Port, Monitor, Failed, Reason);
        {Port, {exit_status, _}} ->
            Failed(Reason);
        {'EXIT', Port, _} ->
            Failed(Reason);
        {'DOWN', Monitor, process, _, _} ->
            close_port(Port),
            Failed(<<"session owner stopped">>);
        stop ->
            port_command(Port, <<"stop">>),
            drain(Port, Monitor, Failed, Reason)
    end.

%% Capture files. Every function answers {ok, _} or {error, Reason} with a
%% readable reason; none of them raises.

%% Writes Bytes at Offset, creating the file (0600) and its directories (0700).
write_at(Path, Offset, Bytes) ->
    attempt(fun() ->
        ok = ensure_directory(filename:dirname(Path)),
        {ok, Device} = file:open(Path, [read, write, raw, binary]),
        try
            ok = file:change_mode(Path, 8#600),
            ok = file:pwrite(Device, Offset, Bytes)
        after
            file:close(Device)
        end,
        nil
    end).

%% At most Length bytes from Offset; a missing file is {error, <<"missing">>}.
read_at(Path, Offset, Length) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, Device} ->
            try file:pread(Device, Offset, Length) of
                {ok, Bytes} -> {ok, Bytes};
                eof -> {ok, <<>>};
                {error, Reason} -> {error, reason(Reason)}
            after
                file:close(Device)
            end;
        {error, enoent} ->
            {error, <<"missing">>};
        {error, Reason} ->
            {error, reason(Reason)}
    end.

size(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, #file_info{size = Size}} -> {ok, Size};
        {error, enoent} -> {error, <<"missing">>};
        {error, Reason} -> {error, reason(Reason)}
    end.

%% The largest length up to Size that does not end inside a UTF-8 sequence.
complete(Path, Size) ->
    From = max(0, Size - 3),
    case read_at(Path, From, Size - From) of
        {ok, Tail} -> {ok, From + complete_tail(Tail, byte_size(Tail))};
        Error -> Error
    end.

complete_tail(Tail, Length) -> complete_tail(Tail, Length, Length - 1).

complete_tail(_, Length, -1) ->
    Length;
complete_tail(Tail, Length, At) ->
    Byte = binary:at(Tail, At),
    Width =
        if
            Byte < 16#80 -> 1;
            Byte band 16#E0 =:= 16#C0 -> 2;
            Byte band 16#F0 =:= 16#E0 -> 3;
            Byte band 16#F8 =:= 16#F0 -> 4;
            true -> continuation
        end,
    case Width of
        continuation -> complete_tail(Tail, Length, At - 1);
        _ when At + Width > Length -> At;
        _ -> Length
    end.

truncate(Path, Size) ->
    attempt(fun() ->
        {ok, Device} = file:open(Path, [read, write, raw, binary]),
        try
            {ok, Size} = file:position(Device, Size),
            ok = file:truncate(Device),
            ok = file:sync(Device)
        after
            file:close(Device)
        end,
        nil
    end).

%% Flushes the file's bytes, then its directory and the directory above, so
%% both its contents and its name survive a power loss. A missing file has
%% nothing to flush.
sync(Path) ->
    case filelib:is_regular(Path) of
        false ->
            {ok, nil};
        true ->
            attempt(fun() ->
                {ok, Device} = file:open(Path, [read, raw]),
                try
                    ok = file:sync(Device)
                after
                    file:close(Device)
                end,
                Directory = filename:dirname(Path),
                ok = sync_directory(Directory),
                ok = sync_directory(filename:dirname(Directory)),
                nil
            end)
    end.

%% A second name for an immutable capture; the new name is made durable.
link(Source, Target) ->
    attempt(fun() ->
        ok = ensure_directory(filename:dirname(Target)),
        case file:delete(Target) of
            ok -> ok;
            {error, enoent} -> ok
        end,
        ok = file:make_link(Source, Target),
        ok = sync_directory(filename:dirname(Target)),
        ok = sync_directory(filename:dirname(filename:dirname(Target))),
        nil
    end).

remove(Path) ->
    case file:del_dir_r(Path) of
        ok -> {ok, nil};
        {error, enoent} -> {ok, nil};
        {error, Reason} -> {error, reason(Reason)}
    end.

%% Names in a directory; a missing directory has none.
entries(Path) ->
    case file:list_dir(Path) of
        {ok, Names} -> {ok, [unicode:characters_to_binary(Name) || Name <- Names]};
        {error, enoent} -> {ok, []};
        {error, Reason} -> {error, reason(Reason)}
    end.

ensure_directory(Directory) ->
    case filelib:is_dir(Directory) of
        true ->
            ok;
        false ->
            ok = ensure_directory(filename:dirname(Directory)),
            case file:make_dir(Directory) of
                ok -> file:change_mode(Directory, 8#700);
                {error, eexist} -> ok
            end
    end.

sync_directory(Directory) ->
    {ok, Device} = file:open(Directory, [read, raw, directory]),
    try
        file:sync(Device)
    after
        file:close(Device)
    end.

attempt(Fun) ->
    try
        {ok, Fun()}
    catch
        error:{badmatch, {error, Reason}} ->
            {error, reason(Reason)};
        Class:Reason ->
            {error, unicode:characters_to_binary(io_lib:format("~p: ~p", [Class, Reason]))}
    end.

reason(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
reason(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).
