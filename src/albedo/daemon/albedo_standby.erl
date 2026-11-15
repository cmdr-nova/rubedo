%% A standby: a started VM with its dependency apps and code loaded, waiting
%% for a CLI to hand it a home. It holds nothing that depends on HOME or
%% ALBEDO_HOME, opens no storage, binds no port and writes no daemon.json.
%% After the handover it returns and the caller runs the ordinary daemon main.
%% See robot-docs/runtime.md, "standby".
-module(albedo_standby).
-export([wait/0, flush/0, exiting/1]).

-include_lib("kernel/include/file.hrl").

-define(TOKEN_BYTES, 32).
-define(HANDOVER_MS, 5000).

%% Returns at once unless ALBEDO_STANDBY_SERVE names a standby directory; then
%% returns only after a handover, with the CLI's environment applied.
wait() ->
    case os:getenv("ALBEDO_STANDBY_SERVE") of
        false -> nil;
        Base -> serve(unicode:characters_to_binary(Base))
    end.

serve(Base) ->
    Digest =
        case sealed_digest() of
            {ok, Sealed} -> Sealed;
            error -> erlang:halt(0)
        end,
    Pid = list_to_binary(os:getpid()),
    Key = binary:part(Digest, 0, 16),
    Paths = #{
        record => filename:join(Base, <<Key/binary, ".json">>),
        socket => filename:join(Base, <<Key/binary, "-", Pid/binary, ".sock">>),
        log => filename:join(Base, <<Key/binary, "-", Pid/binary, ".log">>)
    },
    persistent_term:put({?MODULE, paths}, Paths),
    {ok, Log} = file:open(maps:get(log, Paths), [append, raw, binary]),
    relay(Log),
    Started = os:getenv(),
    Launched = launch_environment(),
    Watcher = watch_parent(os:getenv("ALBEDO_PARENT_PID")),
    owned(Base) orelse leave(),
    live_record(maps:get(record, Paths)) andalso leave(),
    %% Advertised before loading, so a CLI arriving meanwhile starts no other;
    %% it finds no socket yet and boots cold.
    ok = write_record(Paths, Digest, Pid),
    load_code(),
    [erlang:garbage_collect(P) || P <- erlang:processes()],
    Listener = listen(maps:get(socket, Paths)),
    case socket:accept(Listener, 'albedo@daemon@standby':idle_ms()) of
        {ok, Connection} ->
            _ = socket:close(Listener),
            forget(Paths),
            handover(Connection, Digest, Started, Launched, Watcher, Log);
        {error, _} ->
            leave()
    end.

sealed_digest() ->
    case code:lib_dir(albedo) of
        {error, _} ->
            error;
        AppDir ->
            case file:read_file(filename:join(AppDir, <<".build-digest">>), [raw]) of
                {ok, <<Digest:64/binary, $\n>>} ->
                    case 'albedo@daemon@build_identity':build_digest() of
                        Digest -> {ok, Digest};
                        _ -> error
                    end;
                _ ->
                    error
            end
    end.

%% The environment the CLI started this standby with, before the launcher
%% scripts changed it.
launch_environment() ->
    case os:getenv("ALBEDO_STANDBY_ENV") of
        false -> leave();
        Encoded -> json:decode(unicode:characters_to_binary(Encoded))
    end.

%% Only this user reaches the socket: the CLI made the directory 0700, and the
%% standby checks it still is, owned by whoever owns the files it writes.
owned(Base) ->
    Probe = maps:get(log, persistent_term:get({?MODULE, paths})),
    case {file:read_link_info(Base), file:read_file_info(Probe)} of
        {{ok, #file_info{type = directory, mode = Mode, uid = Uid}}, {ok, #file_info{uid = Uid}}} ->
            Mode band 8#077 =:= 0;
        _ ->
            false
    end.

%% Another live standby already advertises this build.
live_record(Record) ->
    case file:read_file(Record, [raw]) of
        {ok, Bytes} ->
            try json:decode(Bytes) of
                #{<<"pid">> := Other} when is_integer(Other) -> alive(Other);
                _ -> false
            catch
                _:_ -> false
            end;
        _ ->
            false
    end.

alive(Pid) ->
    Port = open_port(
        {spawn_executable, "/bin/sh"},
        [{args, ["-c", "kill -0 " ++ integer_to_list(Pid)]}, exit_status, hide, stderr_to_stdout]
    ),
    receive
        {Port, {exit_status, Status}} -> Status =:= 0
    after 5000 -> false
    end.

%% The modules a ready daemon has loaded and those its post-ready warm loads
%% (both recorded by test/manual/record_boot_modules.py), so the daemon that
%% follows loads almost nothing before ready and ends up with the code a cold
%% one has. Loading runs no module code that could capture the environment.
load_code() ->
    Modules = lists:append([manifest(Name) || Name <- ["ready-modules.txt", "boot-modules.txt"]]),
    load_batches(lists:usort(Modules)).

%% Loading everything at once keeps ~30 MB more of the loader's peak; batches
%% of eight take as long.
load_batches([]) ->
    ok;
load_batches(Modules) ->
    {Batch, Rest} = lists:split(min(8, length(Modules)), Modules),
    _ = code:ensure_modules_loaded(Batch),
    load_batches(Rest).

manifest(Name) ->
    case file:read_file(filename:join(albedo_priv:dir(), Name)) of
        {ok, Bytes} ->
            [
                binary_to_atom(Module)
             || Module <- binary:split(Bytes, <<"\n">>, [global]), Module =/= <<>>
            ];
        _ ->
            []
    end.

listen(Path) ->
    _ = file:delete(Path),
    {ok, Socket} = socket:open(local, stream, default),
    ok = socket:bind(Socket, #{family => local, path => Path}),
    ok = socket:listen(Socket, 4),
    Socket.

write_record(Paths, Digest, Pid) ->
    Record = maps:get(record, Paths),
    Temp = <<Record/binary, ".", Pid/binary>>,
    Body = json:encode(#{
        pid => binary_to_integer(Pid), digest => Digest, socket => maps:get(socket, Paths)
    }),
    ok = file:write_file(Temp, Body, [raw]),
    file:rename(Temp, Record).

%% The socket and the record go once a CLI connects, so no second CLI can
%% take this standby; the record stays when a newer standby replaced it.
forget(#{record := Record, socket := Socket}) ->
    _ = file:delete(Socket),
    Own = list_to_integer(os:getpid()),
    case file:read_file(Record, [raw]) of
        {ok, Bytes} ->
            try json:decode(Bytes) of
                #{<<"pid">> := Own} -> _ = file:delete(Record);
                _ -> ok
            catch
                _:_ -> ok
            end;
        _ ->
            ok
    end,
    ok.

leave() ->
    Paths = persistent_term:get({?MODULE, paths}),
    forget(Paths),
    _ = file:delete(maps:get(log, Paths)),
    erlang:halt(0).

%% The CLI sends a 4-byte length, a JSON request and its log descriptor.
%% The standby answers `ok` or `refuse <why>`, and starts only after `go`.
handover(Connection, Digest, Started, Launched, Watcher, Log) ->
    case receive_request(Connection) of
        {ok, Request, Fd} ->
            case 'albedo@daemon@standby':environment(Request, Digest, Started, Launched) of
                {ok, {Environment, Cwd}} ->
                    stop_watching(Watcher),
                    ok = socket:send(Connection, <<"ok\n">>),
                    case socket:recv(Connection, 3, ?HANDOVER_MS) of
                        {ok, <<"go\n">>} -> start(Connection, Environment, Cwd, Fd, Log);
                        _ -> leave()
                    end;
                {error, Why} ->
                    _ = socket:send(Connection, <<"refuse ", Why/binary, "\n">>),
                    leave()
            end;
        error ->
            leave()
    end.

receive_request(Connection) ->
    case socket:recvmsg(Connection, 0, 0, [], ?HANDOVER_MS) of
        {ok, #{
            iov := Iov,
            ctrl := [#{level := socket, type := rights, data := <<Fd:32/native, _/binary>>}]
        }} ->
            case rest(Connection, iolist_to_binary(Iov)) of
                {ok, Body} ->
                    try
                        {ok, json:decode(Body), Fd}
                    catch
                        _:_ -> error
                    end;
                error ->
                    error
            end;
        _ ->
            error
    end.

rest(_, <<Length:32, Body:Length/binary>>) ->
    {ok, Body};
rest(Connection, Partial) ->
    case socket:recv(Connection, 0, ?HANDOVER_MS) of
        {ok, More} -> rest(Connection, <<Partial/binary, More/binary>>);
        _ -> error
    end.

start(Connection, Environment, Cwd, Fd, Log) ->
    Wanted = maps:from_list(Environment),
    [
        os:unsetenv(Name)
     || Entry <- os:getenv(),
        [Name | _] <- [string:split(Entry, "=")],
        not maps:is_key(unicode:characters_to_binary(Name), Wanted)
    ],
    [
        os:putenv(unicode:characters_to_list(Name), unicode:characters_to_list(Value))
     || {Name, Value} <- Environment
    ],
    _ = file:set_cwd(Cwd),
    Sink = open_port({fd, Fd, Fd}, [out, binary]),
    relay_to(Sink),
    _ = file:close(Log),
    _ = file:delete(maps:get(log, persistent_term:get({?MODULE, paths}))),
    Holder = spawn(fun() -> hold(Connection) end),
    ok = socket:setopt(Connection, {otp, controlling_process}, Holder),
    persistent_term:put({?MODULE, connection}, Connection),
    nil.

%% The CLI closes its end once the daemon is ready.
hold(Connection) ->
    _ = socket:recv(Connection, 0, infinity),
    persistent_term:erase({?MODULE, connection}),
    socket:close(Connection).

%% Tells a CLI still waiting on the handover why the daemon is about to halt,
%% which it cannot learn from a process it did not start.
exiting(Status) ->
    case persistent_term:get({?MODULE, connection}, undefined) of
        undefined ->
            nil;
        Connection ->
            _ = socket:send(Connection, <<"exit ", (integer_to_binary(Status))/binary, "\n">>),
            nil
    end.

%% A test runner's standby ends with the runner. The daemon a handover starts
%% watches the parent of the CLI that handed it over instead.
watch_parent(false) ->
    none;
watch_parent(Parent) ->
    case string:to_integer(Parent) of
        {Pid, []} when Pid > 0 ->
            Owner = self(),
            spawn(fun() ->
                Script =
                    "while kill -0 " ++ integer_to_list(Pid) ++
                        " 2>/dev/null && kill -0 $PPID 2>/dev/null; do sleep 1; done",
                Port = open_port({spawn_executable, "/bin/sh"}, [
                    {args, ["-c", Script]}, exit_status, hide
                ]),
                receive
                    {Port, {exit_status, _}} ->
                        leave();
                    {stop, Owner} ->
                        {os_pid, Shell} = erlang:port_info(Port, os_pid),
                        _ = open_port({spawn_executable, "/bin/sh"}, [
                            {args, ["-c", "kill " ++ integer_to_list(Shell)]}, hide
                        ]),
                        Owner ! {stopped, self()}
                end
            end);
        _ ->
            none
    end.

stop_watching(none) ->
    ok;
stop_watching(Watcher) ->
    Ref = monitor(process, Watcher),
    Watcher ! {stop, self()},
    receive
        {stopped, Watcher} ->
            demonitor(Ref, [flush]),
            ok;
        {'DOWN', Ref, process, Watcher, _} ->
            ok
    end.

%% The VM's stdout and stderr, and every port program's, are one pipe whose
%% read end the CLI gave the standby as fd 3. Before the handover the relay
%% copies it to the standby's own log; after it, to the CLI's daemon.log.
relay(Log) ->
    Owner = self(),
    Relay = spawn(fun() ->
        register(albedo_standby_relay, self()),
        Port = open_port({fd, 3, 3}, [in, binary, eof]),
        Owner ! {relaying, self()},
        relay_loop(Port, {file, Log}, <<>>, #{})
    end),
    receive
        {relaying, Relay} -> ok
    after 5000 -> erlang:halt(0)
    end.

relay_to(Sink) ->
    Relay = whereis(albedo_standby_relay),
    Ref = monitor(process, Relay),
    Relay ! {sink, Sink, self(), Ref},
    receive
        {Ref, ok} ->
            demonitor(Ref, [flush]),
            ok
    after 5000 -> ok
    end,
    port_connect(Sink, Relay),
    unlink(Sink).

relay_loop(Port, Sink, Held, Waiting) ->
    receive
        {Port, {data, Data}} ->
            {Rest, Waiting1} = deliver(<<Held/binary, Data/binary>>, Sink, Waiting),
            relay_loop(Port, Sink, Rest, Waiting1);
        {Port, eof} ->
            ok;
        {sink, New, From, Ref} ->
            From ! {Ref, ok},
            relay_loop(Port, {port, New}, Held, Waiting);
        {flush, Token, From} ->
            relay_loop(Port, Sink, Held, Waiting#{Token => From})
    end.

%% Writes everything up to a flush mark, answers the mark's waiter and goes on
%% after it. standby.gleam finds the marks and holds back a cut one.
deliver(Data, Sink, Waiting) ->
    {Pieces, Held} = 'albedo@daemon@standby':split_marks(Data),
    {Held, lists:foldl(fun(Piece, Left) -> piece(Piece, Sink, Left) end, Waiting, Pieces)}.

piece({output, Bytes}, Sink, Waiting) ->
    write(Sink, Bytes),
    Waiting;
piece({mark, Token}, _Sink, Waiting) ->
    case maps:take(Token, Waiting) of
        {From, Left} ->
            From ! {flushed, Token},
            Left;
        error ->
            Waiting
    end.

write({file, Log}, Bytes) ->
    _ = file:write(Log, Bytes),
    ok;
write({port, Port}, Bytes) ->
    port_command(Port, Bytes),
    ok.

%% Returns once everything the VM wrote to stdout or stderr before the call
%% has reached the log; the daemon calls it before it halts.
flush() ->
    case whereis(albedo_standby_relay) of
        undefined ->
            nil;
        Relay ->
            Token = binary:encode_hex(crypto:strong_rand_bytes(?TOKEN_BYTES div 2), lowercase),
            Relay ! {flush, Token, self()},
            Mark = 'albedo@daemon@standby':mark(),
            io:put_chars(standard_error, <<Mark/binary, Token/binary, 0>>),
            receive
                {flushed, Token} -> nil
            after 1000 -> nil
            end
    end.
