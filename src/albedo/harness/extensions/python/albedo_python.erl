%% OS process ownership and port multiplexing; application logic stays in Gleam.
%%
%% The kernel runs detached, in its own session, listening on a unix socket in
%% its run directory (priv/python/albedo_link.py). This module connects to a
%% local kernel's socket itself, through a relay process that speaks as a port
%% would; a remote kernel, or one whose socket path is too long to connect to,
%% is reached through a bridge process (priv/python/albedo_bridge.py) that
%% copies the same 4-byte-framed messages between the port and that socket.
%% Either can die, here or over ssh, without the kernel or its jobs noticing. Every frame
%% after the attach handshake is wrapped as {seq, ack, frame}: what this side
%% sends is persisted through the Gleam link until the kernel acknowledges it,
%% and a reattach resends the rest; a kernel frame already seen is dropped.
%%
%% The kernel owns the process group of every job it starts. This module records
%% the job groups the kernel reports, so it can still end them when the kernel
%% cannot. Termination is a checked ladder run by a separate helper process
%% (priv/python/albedo_signal.py): it keeps working when the kernel is wedged,
%% and it returns a structured verdict instead of kill(1) exit statuses the
%% supervisor would have to guess at.
%%
%% While the kernel has work, this process probes it: a `{"ping": n}` the
%% link's reader thread answers with `{"pong": n}` whenever it can take the
%% GIL. Unanswered pings are explained by the process itself (its state and
%% CPU time) to the log and to a waiting model; what ends such a kernel is a
%% cell's deadline, which this process keeps for backgrounded cells too since
%% the kernel's own timers cannot fire then, or the idle limit for a kernel
%% asleep or stopped with nothing bounding it (robot-docs/kernel.md, "wedges").
-module(albedo_python).
-export([
    start/1,
    execute/5,
    interrupt/1,
    stop/1,
    detach/1,
    events/1,
    alive/1,
    os_pid/1,
    job_count/1,
    stop_job/2,
    local_paths/0,
    paths/0,
    fallback_paths/0,
    grace/0,
    rebind/2,
    clean_environment/0
]).
-export([stale/1, mark_stale/2]).
-export([
    observation/1, stop_recorded/2, stop_jobs/1, job_list/1, job_read/4, open_claims/1, cell_claim/2
]).
-export([watch/2, unwatch/1]).
%% hibernate continuations
-export([loop/1, relay_loop/3]).
-export([start_spare/1, stop_spare/1, spare_current/1, live_work/1, bloated/1, discover/2]).
%% pure, for test/harness/kernel_wedge_test.gleam
-export([classify/4, cpu_ms/1]).
%% pure, for test/harness/cell_claim_test.gleam
-export([claim_wait/2, late_claim/1]).

-define(PROTOCOL, 1).
%% Bridge, kernel and plugins, end to end. A kernel that exits fails at once
%% (exit_status), and the bridge itself fails one that dies before it binds;
%% this only bounds a live one, which a busy machine can slow well past 10 s.
-define(STARTUP_TIMEOUT, 120000).
%% must exceed the kernel's own cleanup deadline
-define(SHUTDOWN_GRACE, 2000).
%% bounded status wait for one helper process
-define(HELPER_WAIT, 4000).
%% bounded verdict size
-define(HELPER_OUTPUT, 65536).
-define(TERM_MS, 250).
-define(KILL_MS, 1000).
%% a kernel that ignored shutdown gets less patience
-define(ESCALATE_TERM_MS, 200).
-define(ESCALATE_KILL_MS, 500).
%% a kernel frame is acknowledged within this
-define(ACK_DELAY, 100).
%% the bridge's exit status when no kernel is there
-define(GONE, 3).
%% in the run directory (albedo_link.SOCKET)
-define(SOCKET, "kernel.sock").
%% bytes a unix socket path may take, with its NUL
-define(SUN_PATH, 104).
%% a remote bridge's when the workspace is no folder
-define(NO_FOLDER, 4).
%% ssh's own
-define(SSH_FAILED, 255).
%% a helper run over ssh
-define(REMOTE_HELPER_WAIT, 15000).
%% give up waiting for remote job stop confirmation
-define(REMOTE_STOP_TIMEOUT, 15000).
%% give up waiting for the kernel to answer a job list or read
-define(ASK_TIMEOUT, 10000).
%% A cell claim holds the opening of a turn, so a kernel too slow to answer
%% (native code holding its GIL) leaves the call to the stand-in instead.
-define(CLAIM_TIMEOUT, 1000).
-define(REATTACH_MAX_MS, 2000).
%% consecutive failed attaches before giving up
-define(REATTACH_TRIES, 40).
-define(REMOTE_REATTACH_MAX_MS, 30000).
%% past a remote kernel's grace before it is given up
-define(GRACE_MARGIN_S, 60).
%% without a fork before the zygote exits
-define(ZYGOTE_IDLE_MS, 60000).
%% saved trees kept besides the newest
-define(GOOD_KEPT, 4).
%% bytes of kernel.log a failed boot reports
-define(LOG_TAIL, 2000).
%% Liveness probes, while the kernel has work (robot-docs/kernel.md, "wedges").

%% between pings, and the wait for each answer
-define(PROBE_MS, 5000).
%% unanswered pings before the process is judged
-define(PROBE_MISSES, 3).
%% under a twentieth of the window on the CPU is asleep
-define(ASLEEP_CPU_DIVISOR, 20).
%% past a backgrounded cell's deadline before the owner interrupts it
-define(BACKSTOP_GRACE_MS, 10000).
%% past that interrupt before the kernel is ended
-define(BACKSTOP_KILL_MS, 2000).

%% A custodian owns the launcher until a detached spare is adopted or stopped.
start_spare(Owner) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() -> spare_start(Owner, Parent, Ref) end),
    receive
        {Ref, Result} ->
            demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, Reason} ->
            {error, {unavailable, detail(Reason)}}
    after ?STARTUP_TIMEOUT ->
        Pid ! stop,
        demonitor(Mon, [flush]),
        {error, {unavailable, <<"spare startup timed out">>}}
    end.

spare_current({spare, Pid}) -> is_process_alive(Pid).

stop_spare({spare, Pid}) ->
    case spare_request(Pid, stop) of
        {error, lost} -> {ok, nil};
        Result -> Result
    end.

spare_request(Pid, Request) ->
    Alias = alias(),
    Mon = monitor(process, Pid),
    Pid ! {spare_call, Alias, Mon, Request},
    Result =
        receive
            {Mon, Reply} -> Reply;
            {'DOWN', Mon, process, Pid, _} -> {error, lost}
        after ?STARTUP_TIMEOUT + ?HELPER_WAIT -> {error, <<"spare did not answer">>}
        end,
    unalias(Alias),
    demonitor(Mon, [flush]),
    Result.

spare_start(Owner, Parent, Ref) ->
    process_flag(trap_exit, true),
    Watch = monitor(process, Owner),
    Ready =
        case zygote_path(Owner) of
            {ok, Path} ->
                case spare_ready(spare_connect(Path), Watch, Owner) of
                    stale ->
                        spare_ready(spare_port(), Watch, Owner);
                    {error, Failed} ->
                        log({zygote_fork_failed, Failed}),
                        spare_ready(spare_port(), Watch, Owner);
                    Forked ->
                        Forked
                end;
            none ->
                spare_ready(spare_port(), Watch, Owner)
        end,
    case Ready of
        {ok, Chan, Fields = #{<<"pid">> := Pid}} ->
            albedo_inspect:label(<<"albedo_spare">>, integer_to_binary(Pid)),
            Parent ! {Ref, {ok, {spare, self()}}},
            spare_wait(Chan, Watch, target_of(Fields));
        {error, Reason} ->
            Parent ! {Ref, {error, Reason}};
        owner_down ->
            ok
    end.

%% A spare's stdio is a port to a fresh interpreter, or a connection to a
%% child the zygote forked for it; both carry the same lines.
spare_port() ->
    case paths() of
        {error, Reason} ->
            {error, Reason};
        {ok, {Python, Bridge}} ->
            Script = filename:join(filename:dirname(Bridge), <<"albedo_spare.py">>),
            Executable = albedo_process_name:python(Python, "spare"),
            %% No exit_status: with it, erts holds the eof until the process exits.
            {ok,
                open_port(
                    {spawn_executable, binary_to_list(Executable)},
                    [
                        binary,
                        {line, 1048576},
                        use_stdio,
                        eof,
                        hide,
                        {args, ["-u", binary_to_list(Script), os:getenv("ALBEDO_HOME", "")]},
                        {env, clean_environment()}
                    ]
                )}
    end.

spare_connect(Path) ->
    case
        gen_tcp:connect(
            {local, Path},
            0,
            [local, binary, {packet, line}, {buffer, 1048576}, {active, true}],
            1000
        )
    of
        {ok, Socket} -> {ok, Socket};
        {error, Reason} -> {error, {unavailable, detail(Reason)}}
    end.

spare_ready({error, Reason}, _, _) ->
    {error, Reason};
spare_ready({ok, Chan}, Watch, Owner) ->
    Line =
        receive
            {Chan, {data, {eol, Data}}} -> {line, Data};
            {tcp, Chan, Data} -> {line, string:trim(Data, trailing, "\n")};
            {Chan, eof} -> closed;
            {tcp_closed, Chan} -> closed;
            {'DOWN', Watch, process, Owner, _} -> owner_down
        after ?STARTUP_TIMEOUT -> timeout
        end,
    case Line of
        {line, Text} ->
            case
                try
                    json:decode(Text)
                catch
                    _:_ -> #{}
                end
            of
                Ready = #{<<"ready">> := Bundle, <<"pid">> := Pid} when
                    is_binary(Bundle), is_integer(Pid), Pid > 1
                ->
                    {ok, Chan, Ready};
                %% A zygote whose bundle changed refuses the fork and exits.
                #{<<"stale">> := _} ->
                    chan_close(Chan),
                    stale;
                _ ->
                    chan_close(Chan),
                    {error, {unavailable, <<"invalid spare readiness">>}}
            end;
        closed ->
            chan_close(Chan),
            {error, {unavailable, <<"spare exited before imports completed">>}};
        timeout ->
            chan_close(Chan),
            {error, {unavailable, <<"spare imports timed out">>}};
        owner_down ->
            chan_close(Chan),
            owner_down
    end.

%% A gen_tcp socket is a port too, so only the driver tells them apart.
chan_send(Chan, Data) ->
    case socket_chan(Chan) of
        true -> gen_tcp:send(Chan, Data);
        false -> port_command(Chan, Data)
    end.

chan_close(Chan) ->
    case socket_chan(Chan) of
        true -> gen_tcp:close(Chan);
        false -> catch port_close(Chan)
    end.

socket_chan(Chan) -> erlang:port_info(Chan, name) =:= {name, "tcp_inet"}.

spare_wait(Chan, Watch, Target) ->
    receive
        {spare_call, From, Ref, stop} ->
            case spare_cleanup(Chan, Target) of
                {ok, nil} ->
                    From ! {Ref, {ok, nil}};
                Error ->
                    From ! {Ref, Error},
                    spare_wait(Chan, Watch, Target)
            end;
        {spare_call, From, Ref, {adopt, Spec}} ->
            chan_send(Chan, adoption(Spec)),
            spare_adopting(Chan, Watch, Target, From, Ref, maps:get(run_dir, Spec));
        stop ->
            spare_cleanup(Chan, Target);
        {'DOWN', Watch, process, _, _} ->
            spare_cleanup(Chan, Target);
        {Chan, eof} ->
            spare_cleanup(Chan, Target);
        {tcp_closed, Chan} ->
            spare_cleanup(Chan, Target);
        {'EXIT', Chan, _} ->
            spare_cleanup(Chan, Target)
    end.

%% The adopted kernel closes its stdout once its socket listens; a spare that
%% died closes it too, so the socket decides.
spare_adopting(Chan, Watch, Target, From, Ref, RunDir) ->
    receive
        {Chan, {data, _}} ->
            spare_adopting(Chan, Watch, Target, From, Ref, RunDir);
        {tcp, Chan, _} ->
            spare_adopting(Chan, Watch, Target, From, Ref, RunDir);
        Closed when Closed =:= {Chan, eof}; Closed =:= {tcp_closed, Chan} ->
            Socket = <<RunDir/binary, "/", ?SOCKET>>,
            case gen_tcp:connect({local, Socket}, 0, [local], 1000) of
                {ok, Connection} ->
                    gen_tcp:close(Connection),
                    chan_close(Chan),
                    From ! {Ref, {ok, nil}};
                {error, _} ->
                    case spare_cleanup(Chan, Target) of
                        {ok, nil} -> From ! {Ref, {error, lost}};
                        Error -> From ! {Ref, Error}
                    end
            end;
        {'DOWN', Watch, process, _, _} ->
            spare_cleanup(Chan, Target),
            From ! {Ref, {error, <<"spare owner stopped">>}}
    after ?STARTUP_TIMEOUT ->
        spare_cleanup(Chan, Target),
        From ! {Ref, {error, <<"spare adoption timed out">>}}
    end.

spare_cleanup(Chan, Target) ->
    chan_close(Chan),
    case
        verdict(
            supervise(#{remote => none}, [target_spec(<<"spare">>, Target)], ?TERM_MS, ?KILL_MS)
        )
    of
        ok -> {ok, nil};
        Error -> Error
    end.

%% The one line a spare adopts: the session's identity and the environment a
%% launched kernel gets, the daemon's with clean_environment/0 applied.
adoption(Spec) ->
    Changes = clean_environment(),
    Inherited = [
        {Name, Value}
     || Entry <- os:getenv(),
        [Name, Value] <- [string:split(Entry, "=")],
        not lists:keymember(Name, 1, Changes)
    ],
    Environment = maps:from_list([
        {unicode:characters_to_binary(Name), unicode:characters_to_binary(Value)}
     || {Name, Value} <- Inherited ++ Changes, Value =/= false
    ]),
    [json:encode(Spec#{environment => Environment}), $\n].

%% A cold open with no spare in hand forks one from a zygote that is already
%% running (a fork costs ~5 ms of CPU where a launch costs ~100), adopting it
%% at once; without a zygote, or when the fork fails, the caller launches.
forked_launch(S) ->
    case whereis(albedo_zygote) of
        undefined ->
            error;
        Holder ->
            Alias = alias(),
            Mon = monitor(process, Holder),
            Holder ! {zygote_path, Alias, Mon, any},
            Path =
                receive
                    {Mon, {ok, P}} -> P;
                    {Mon, _} -> none;
                    {'DOWN', Mon, process, Holder, _} -> none
                after ?STARTUP_TIMEOUT -> none
                end,
            unalias(Alias),
            demonitor(Mon, [flush]),
            case Path of
                none -> error;
                _ -> forked_adopt(Path, S)
            end
    end.

forked_adopt(Path, S) ->
    %% no owner to watch: the relay waits itself
    Watch = make_ref(),
    case spare_ready(spare_connect(Path), Watch, self()) of
        {ok, Chan, Ready} ->
            Ref = make_ref(),
            Spec = #{
                cwd => maps:get(cwd, S),
                run_dir => maps:get(run_dir, S),
                modules => maps:get(modules, S),
                token => maps:get(token, S)
            },
            chan_send(Chan, adoption(Spec)),
            spare_adopting(Chan, Watch, target_of(Ready), self(), Ref, maps:get(run_dir, Spec)),
            receive
                {Ref, {ok, nil}} -> ok;
                {Ref, _} -> error
            end;
        stale ->
            error;
        Failed ->
            log({zygote_fork_failed, Failed}),
            error
    end.

%% The zygote: one interpreter per daemon that imported what a spare imports
%% and forks a child per spare (albedo_zygote.py). Linux only unless
%% ALBEDO_KERNEL_ZYGOTE=1; 0 turns it off. It serves the first runtime owner
%% that asks, stops with that owner, and exits on its own once the bundle
%% changes, so the next spare starts a fresh one. None means "use a port".
zygote_path(Owner) ->
    Enabled =
        case os:getenv("ALBEDO_KERNEL_ZYGOTE") of
            "0" -> false;
            "1" -> true;
            _ -> os:type() =:= {unix, linux}
        end,
    case Enabled of
        false ->
            none;
        true ->
            Holder =
                case whereis(albedo_zygote) of
                    undefined -> zygote_holder(Owner);
                    Pid -> Pid
                end,
            Alias = alias(),
            Mon = monitor(process, Holder),
            Holder ! {zygote_path, Alias, Mon, Owner},
            Result =
                receive
                    {Mon, Reply} -> Reply;
                    {'DOWN', Mon, process, Holder, _} -> none
                after ?STARTUP_TIMEOUT -> none
                end,
            unalias(Alias),
            demonitor(Mon, [flush]),
            Result
    end.

%% The holder is registered before it starts, so spares warming together
%% share one zygote rather than one of them starting a spare directly.
zygote_holder(Owner) ->
    Pid = spawn(fun() ->
        receive
            start -> zygote_start(Owner)
        end
    end),
    try register(albedo_zygote, Pid) of
        true ->
            Pid ! start,
            Pid
    catch
        error:badarg ->
            exit(Pid, kill),
            case whereis(albedo_zygote) of
                undefined -> zygote_holder(Owner);
                Holder -> Holder
            end
    end.

zygote_start(Owner) ->
    albedo_inspect:label(<<"albedo_zygote">>, <<>>),
    Watch = monitor(process, Owner),
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-z-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    Path = filename:join(Dir, "s"),
    case {file:make_dir(Dir), paths()} of
        {ok, {ok, {Python, Bridge}}} ->
            ok = file:change_mode(Dir, 8#700),
            Script = filename:join(filename:dirname(Bridge), <<"albedo_zygote.py">>),
            Executable = albedo_process_name:python(Python, "zygote"),
            Port = open_port(
                {spawn_executable, binary_to_list(Executable)},
                [
                    binary,
                    {line, 1048576},
                    use_stdio,
                    eof,
                    hide,
                    {args, ["-u", binary_to_list(Script), Path]},
                    {env, clean_environment()}
                ]
            ),
            Ready =
                receive
                    {Port, {data, {eol, _}}} -> ok;
                    {Port, eof} -> closed
                after ?STARTUP_TIMEOUT -> timeout
                end,
            case Ready of
                ok -> zygote_loop(Owner, Watch, Port, list_to_binary(Path));
                closed -> log({zygote_failed, <<"exited before it was ready">>});
                timeout -> log({zygote_failed, <<"imports timed out">>})
            end,
            catch port_close(Port);
        {{error, Reason}, _} ->
            log({zygote_failed, {make_dir, Dir, Reason}});
        {_, {error, Reason}} ->
            log({zygote_failed, Reason})
    end,
    file:del_dir_r(Dir).

%% It exits once a minute passes with no fork asked of it; the next spare
%% starts another.
zygote_loop(Owner, Watch, Port, Path) ->
    receive
        {zygote_path, From, Ref, Asker} ->
            From !
                {Ref,
                    case Asker of
                        Owner -> {ok, Path};
                        any -> {ok, Path};
                        _ -> none
                    end},
            zygote_loop(Owner, Watch, Port, Path);
        {'DOWN', Watch, process, Owner, _} ->
            ok;
        {Port, eof} ->
            ok;
        {Port, {data, _}} ->
            zygote_loop(Owner, Watch, Port, Path)
    after albedo_clock:delay(?ZYGOTE_IDLE_MS) -> ok
    end.

warm_launch(S = #{fallback := true}, Launch) when map_get(spare, S) =:= none ->
    %% The zygote imported the daemon's own tree, the one that just failed.
    launch(Launch);
warm_launch(S, Launch) ->
    case maps:get(spare, S, none) of
        none ->
            case forked_launch(S) of
                ok -> 0;
                error -> launch(Launch)
            end;
        {some, {spare, Pid}} ->
            Spec = #{
                cwd => maps:get(cwd, S),
                run_dir => maps:get(run_dir, S),
                modules => maps:get(modules, S),
                token => maps:get(token, S)
            },
            case spare_request(Pid, {adopt, Spec}) of
                {ok, nil} -> 0;
                {error, lost} -> launch(Launch);
                {error, _} -> ?GONE
            end
    end.

%% Boot is the Gleam kernel.Boot record; Link is kernel.Link.
start(
    {boot, Owner, Python, Bridge, Cwd, Host, Modules, Link, RunDir, Kernel, Token, Grace, OutSeq,
        Owned, Fresh, Remote, Spare}
) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        albedo_inspect:label(<<"albedo_kernel">>, Kernel),
        process_flag(trap_exit, true),
        monitor(process, Owner),
        %% What the record says the kernel owned, so a kernel found dead at
        %% this attach still has its groups ended.
        {Target, Groups} = owned(Owned),
        ObservationTable = ets:new(albedo_kernel_observation_cache, [set, protected]),
        put(albedo_kernel_observation_table, ObservationTable),
        S = #{
            port => none,
            host => Host,
            link => Link,
            owner => Owner,
            active => none,
            events => [],
            groups => Groups,
            external => 0,
            awaited_external => 0,
            external_jobs => [],
            cells => 0,
            target => Target,
            python => Python,
            bridge => Bridge,
            cwd => Cwd,
            remote => Remote,
            spare => Spare,
            modules => Modules,
            run_dir => RunDir,
            kernel => Kernel,
            token => Token,
            observation_table => ObservationTable,
            grace => Grace,
            in => 0,
            acked => 0,
            kack => 0,
            kdropped => 0,
            out => OutSeq,
            calls => #{},
            stopping => #{},
            asking => #{},
            bundle => none,
            kernel_bundle => none,
            retries => 0,
            reattach => none,
            flush => none,
            give_up => none,
            stale => none,
            %% Cells sent and not yet answered (by id: deadline, start, first
            %% line, journaled), those answered as backgrounded and still kept
            %% to their deadline here, and the liveness probe (below).
            started => #{},
            cell_meta => #{},
            running => #{},
            background_cells => [],
            probe_timer => none,
            probe_seq => 0,
            probe_outstanding => none,
            probe_misses => 0,
            probe_cpu => none,
            unresponsive => false
        },
        Mode =
            case Fresh of
                true -> start;
                false -> attach
            end,
        case open_bridge(S, Mode) of
            {ok, S1} ->
                startup(
                    S1, Mode, Parent, Ref, erlang:monotonic_time(millisecond) + ?STARTUP_TIMEOUT
                );
            {error, Reason} ->
                Parent ! {Ref, {error, {unavailable, detail(Reason)}}}
        end
    end),
    receive
        {Ref, Result} ->
            demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, _} ->
            {error, lost}
    end.

%% A bridge that starts the kernel, or one that attaches to the running one.
%% The attach frame goes first either way: the token, what we have seen, and
%% how long the kernel may outlive a dropped connection. A remote kernel's
%% bridge is the same argv run over ssh, so a dropped ssh connection is just
%% a bridge that exited. A local kernel gets a relay instead of a bridge.
open_bridge(S = #{remote := none, run_dir := RunDir}, Mode) when
    byte_size(RunDir) + byte_size(<<"/", ?SOCKET>>) < ?SUN_PATH
->
    open_relay(S, Mode);
open_bridge(S = #{python := Python, bridge := Bridge, run_dir := RunDir}, Mode) ->
    {Args, Cd} =
        case Mode of
            start -> {[<<"start">>, RunDir, maps:get(modules, S)], maps:get(cwd, S)};
            attach -> {[<<"attach">>, RunDir], <<"/">>}
        end,
    %% A remote bridge's command line is fixed (albedo_ssh.py builds and
    %% quotes it); its arguments and folder go as the first frame instead.
    {Exe, Argv, Dir, Env, First} =
        case maps:get(remote, S) of
            none ->
                {
                    albedo_process_name:python(Python, "bridge"),
                    [<<"-u">>, Bridge | Args],
                    Cd,
                    clean_environment(),
                    []
                };
            {some, {remote, {commands, _, Command, _, _, _, _, _}, _}} ->
                Spec =
                    case Mode of
                        start -> #{argv => Args, cwd => Cd};
                        attach -> #{argv => Args}
                    end,
                {Ssh, SshArgs, Local, SshEnv} = ssh_command(S, Command),
                {Ssh, SshArgs, Local, SshEnv, [json:encode(#{bridge => Spec})]}
        end,
    try
        open_port(
            {spawn_executable, binary_to_list(Exe)},
            [
                binary,
                {packet, 4},
                use_stdio,
                exit_status,
                hide,
                {args, [binary_to_list(A) || A <- Argv]},
                {cd, binary_to_list(Dir)},
                {env, Env}
            ]
        )
    of
        Port -> {ok, handshake(S, Port, First)}
    catch
        _:Reason -> {error, Reason}
    end.

%% The relay announces nothing, so the bundle a bridge would have announced
%% is read here, from the tree the kernel starts from.
open_relay(S = #{python := Python, bridge := Bridge, run_dir := RunDir}, Mode) ->
    Owner = self(),
    Launch =
        case Mode of
            start ->
                ok = ensure_run_dir(RunDir),
                {Python,
                    [
                        <<"-u">>,
                        filename:join(filename:dirname(Bridge), <<"albedo_kernel.py">>),
                        <<"--run">>,
                        RunDir,
                        maps:get(modules, S)
                    ],
                    maps:get(cwd, S), maps:get(token, S)};
            attach ->
                none
        end,
    Socket = <<RunDir/binary, "/", ?SOCKET>>,
    Kernel = maps:get(kernel, S),
    Warm = (maps:with([spare, cwd, run_dir, modules, token], S))#{fallback => not primary(Bridge)},
    Relay = spawn(fun() ->
        albedo_inspect:label(<<"albedo_relay">>, Kernel),
        relay(Owner, Launch, Socket, Warm)
    end),
    {ok, handshake(S#{bundle => bundle_digest(filename:dirname(Bridge))}, Relay, [])}.

%% The kernel chdirs into its run directory before anything else, so the daemon
%% makes it rather than trusting the entry script to: a replaced or older
%% entry script (a test gate, a bundle from before `--run`) skips that step.
ensure_run_dir(RunDir) ->
    ok = filelib:ensure_dir(filename:join(RunDir, <<"x">>)),
    _ = file:change_mode(RunDir, 8#700),
    ok.

handshake(S, Port, First) ->
    Attach = #{
        attach => #{
            kernel => maps:get(kernel, S),
            token => maps:get(token, S),
            ack => maps:get(in, S),
            grace => maps:get(grace, S)
        }
    },
    _ = [send_port(Port, Frame) || Frame <- First ++ [json:encode(Attach)]],
    S#{
        port => Port,
        acked => maps:get(in, S),
        greeted => false,
        hello_by => erlang:monotonic_time(millisecond) + albedo_clock:delay(?REATTACH_MAX_MS)
    }.

%% Owns a local kernel's socket for Owner and speaks as a bridge port would:
%% {self(), {data, Frame}} and {self(), {exit_status, Status}} go out,
%% {Owner, {command, Frame}} and {Owner, close} come in. Starting a kernel
%% waits until it listens, without a bridge process.
relay(Owner, Launch, Socket, Warm) ->
    Watch = monitor(process, Owner),
    Status =
        case Launch of
            none -> 0;
            _ -> warm_launch(Warm, Launch)
        end,
    Connected =
        Status =:= 0 andalso
            gen_tcp:connect({local, Socket}, 0, [local, binary, {packet, 4}, {active, true}]),
    case Connected of
        {ok, Connection} ->
            relay_loop(Owner, Watch, Connection);
        false ->
            Owner ! {self(), {exit_status, Status}};
        {error, Gone} when Gone =:= enoent; Gone =:= econnrefused; Gone =:= enotdir ->
            Owner ! {self(), {exit_status, ?GONE}};
        {error, _} ->
            Owner ! {self(), {exit_status, 1}}
    end.

relay_loop(Owner, Watch, Connection) ->
    receive
        {tcp, Connection, Data} ->
            Owner ! {self(), {data, Data}},
            relay_loop(Owner, Watch, Connection);
        {Owner, {command, Data}} ->
            _ = gen_tcp:send(Connection, Data),
            relay_loop(Owner, Watch, Connection);
        {tcp_closed, Connection} ->
            Owner ! {self(), {exit_status, 0}};
        {tcp_error, Connection, _} ->
            Owner ! {self(), {exit_status, 0}};
        {Owner, close} ->
            gen_tcp:close(Connection);
        {'DOWN', Watch, process, Owner, _} ->
            gen_tcp:close(Connection)
    after albedo_clock:delay(100) ->
        erlang:hibernate(?MODULE, relay_loop, [Owner, Watch, Connection])
    end.

%% Starts the kernel itself, the token as its one line of stdin. The kernel
%% closes its stdout once it listens (or exits); 0 then means "try the socket".
%% No exit_status: with it, erts holds the eof until the kernel exits.
launch({Python, Args, Cwd, Token}) ->
    Executable = albedo_process_name:python(Python, "kernel"),
    try
        open_port(
            {spawn_executable, binary_to_list(Executable)},
            [
                binary,
                eof,
                use_stdio,
                hide,
                {args, [binary_to_list(A) || A <- Args]},
                {cd, binary_to_list(Cwd)},
                {env, clean_environment()}
            ]
        )
    of
        Port ->
            port_command(Port, [Token, $\n]),
            launched(Port)
    catch
        _:_ -> 1
    end.

launched(Port) ->
    receive
        {Port, eof} ->
            catch port_close(Port),
            0;
        {Port, {data, _}} ->
            launched(Port)
    end.

%% albedo_bundle.digest() of the tree at Root: sha256 over each .py file's
%% relative path and bytes, ordered by path components as pathlib sorts.
bundle_digest(Root) ->
    try
        Hash = lists:foldl(
            fun(Parts, Acc) ->
                Relative = filename:join(Parts),
                {ok, Bytes} = file:read_file(filename:join(Root, Relative)),
                crypto:hash_update(crypto:hash_update(Acc, Relative), Bytes)
            end,
            crypto:hash_init(sha256),
            lists:sort(python_files(Root, []))
        ),
        binary:encode_hex(crypto:hash_final(Hash), lowercase)
    catch
        _:_ -> none
    end.

python_files(Root, Dir) ->
    {ok, Names} = file:list_dir(filename:join([Root | Dir])),
    lists:flatmap(
        fun(Name) ->
            Parts = Dir ++ [unicode:characters_to_binary(Name)],
            case filelib:is_dir(filename:join([Root | Parts])) of
                true ->
                    python_files(Root, Parts);
                false ->
                    case binary:longest_common_suffix([lists:last(Parts), <<".py">>]) of
                        3 -> [Parts];
                        _ -> []
                    end
            end
        end,
        Names
    ).

%% Plugin setup can call the host or start a job before the ready handshake.
%% Keep admission and ownership responsive through the same absolute boot deadline.
startup(S = #{port := Port}, Mode, Parent, Ref, Deadline) ->
    After = max(1, hello_deadline(S, Mode, Deadline) - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when byte_size(Data) =< 8388608 ->
            case wire(Data, S) of
                {frame, #{<<"type">> := <<"ready">>} = Ready, S1} ->
                    S2 = S1#{target => target_of(Ready)},
                    case S2 of
                        %% A kernel booted now from the current bundle can only be
                        %% stale when this daemon and that bundle disagree; swapping
                        %% it would boot another just like it, forever.
                        #{stale := Stale} when Mode =:= start, Stale =/= none ->
                            startup_fail(S2, Parent, Ref, {unavailable, out_of_step(Stale)});
                        _ when Mode =:= start ->
                            keep_good(S2),
                            started(S2, Parent, Ref);
                        _ ->
                            started(S2, Parent, Ref)
                    end;
                {frame, #{<<"type">> := <<"startup_error">>, <<"message">> := Message}, S1} when
                    is_binary(Message)
                ->
                    startup_fail(S1, Parent, Ref, {unavailable, Message});
                {frame, Frame, S1} ->
                    startup(handle_frame(Frame, S1), Mode, Parent, Ref, Deadline);
                {hello, Hello, S1} ->
                    S2 = hello(Hello, S1),
                    case maps:get(<<"ready">>, Hello, false) of
                        true when Mode =:= attach -> started(S2, Parent, Ref);
                        _ -> startup(S2, Mode, Parent, Ref, Deadline)
                    end;
                {refused, _, S1} ->
                    startup_fail(S1, Parent, Ref, lost);
                {skip, S1} ->
                    startup(S1, Mode, Parent, Ref, Deadline);
                invalid when Mode =:= attach -> unreachable(S, Parent, Ref, invalid_handshake);
                invalid ->
                    startup_fail(S, Parent, Ref, {unavailable, <<"invalid kernel handshake">>})
            end;
        {host_reply, Id, Reply} ->
            startup(host_reply(Id, Reply, S), Mode, Parent, Ref, Deadline);
        flush_ack ->
            startup(flush_ack(S), Mode, Parent, Ref, Deadline);
        {Port, {data, _}} when Mode =:= attach -> unreachable(S, Parent, Ref, invalid_handshake);
        {Port, {data, _}} ->
            startup_fail(S, Parent, Ref, {unavailable, <<"invalid kernel handshake">>});
        {Port, {exit_status, ?GONE}} when Mode =:= attach ->
            case gone(S) of
                true -> startup_fail(S#{port => none}, Parent, Ref, lost);
                false -> unreachable(S#{port => none}, Parent, Ref, refused)
            end;
        %% Only "no kernel there" or a refusal proves a recorded kernel gone.
        %% Any other end of an attach (ssh down, a socket that refuses us for
        %% another reason, a timeout) is a connection that dropped: the kernel
        %% stays ours and is attached again in the background, as after a drop
        %% mid-session. Ending it here would end a live namespace and its jobs.
        {Port, {exit_status, Status}} when Mode =:= attach ->
            unreachable(S#{port => none}, Parent, Ref, {exit_status, Status});
        {Port, {exit_status, ?NO_FOLDER}} when Mode =:= start, map_get(remote, S) =/= none ->
            startup_fail(
                S#{port => none},
                Parent,
                Ref,
                {unavailable, <<(maps:get(cwd, S))/binary, " is not a folder there">>}
            );
        {Port, {exit_status, ?SSH_FAILED}} when map_get(remote, S) =/= none ->
            startup_fail(
                S#{port => none}, Parent, Ref, {unavailable, <<"ssh to the kernel's host failed">>}
            );
        {Port, {exit_status, _}} ->
            startup_fail(
                S#{port => none}, Parent, Ref, {unavailable, <<"python exited at startup">>}
            );
        {'DOWN', _, process, _, _} when Mode =:= attach ->
            %% The daemon is stopping: let the kernel be, as a detach would.
            close_port(Port),
            Parent ! {Ref, {error, {unavailable, <<"kernel owner stopped during attach">>}}};
        {'DOWN', _, process, _, _} ->
            startup_fail(S, Parent, Ref, lost)
    after After ->
        case Mode of
            attach when map_get(greeted, S) =:= false, map_get(remote, S) =:= none ->
                no_hello_at_attach(S, Parent, Ref);
            attach ->
                unreachable(S, Parent, Ref, startup_timeout);
            start ->
                startup_fail(S, Parent, Ref, {unavailable, <<"python startup timed out">>})
        end
    end.

out_of_step(protocol) ->
    <<"the python kernel speaks another protocol than this daemon: albedo's python bundle and daemon are out of step; reinstall or rebuild albedo">>;
out_of_step(_) ->
    <<"the python kernel reports another bundle than its bridge: albedo's python files changed while it booted, or are out of step; try again">>.

started(S, Parent, Ref) ->
    S1 = publish_observation(S),
    Parent ! {Ref, {ok, self()}},
    loop(S1).

publish_observation(S) ->
    ets:insert(
        maps:get(observation_table, S),
        [
            {observation, {ok, observation_value(S)}},
            {os_pid, os_pid_value(S)},
            {job_count, {ok, job_count_value(S)}},
            {live_work,
                case maps:get(quiescent, S, false) of
                    true -> {ok, job_count_value(S)};
                    false -> {error, nil}
                end},
            {bloated, maps:get(bloated, S, false)}
        ]
    ),
    S.

os_pid_value(#{target := #{pid := KernelPid}, remote := none}) -> {ok, KernelPid};
os_pid_value(_) -> {error, nil}.

job_count_value(S) ->
    maps:size(maps:get(groups, S)) + maps:get(external, S, 0) + maps:get(cells, S, 0).

observation_value(S) ->
    Build =
        case maps:get(kernel_bundle, S) of
            Value when is_binary(Value) -> {some, Value};
            _ -> none
        end,
    Stale =
        case maps:get(stale, S) of
            none -> none;
            Reason -> {some, Reason}
        end,
    Jobs = maps:get(groups, S),
    Remote = maps:get(external_jobs, S, []),
    BgCells = background_cells(S),
    BgIds = sets:from_list([Id || #{id := Id} <- BgCells]),
    UnparentedLocal = length([
        1
     || _ := Group <- Jobs, not is_parented(maps:get(cell, Group, nil), BgIds)
    ]),
    UnlistedExternal = max(0, maps:get(external, S, 0) - length(Remote)),
    UnparentedRemote = length([1 || Job <- Remote, not is_parented(maps:get(cell, Job, nil), BgIds)]),
    Count = length(BgCells) + UnparentedLocal + UnparentedRemote + UnlistedExternal,
    JobIds = lists:sublist(lists:sort(maps:keys(Jobs)), 200),
    Unlisted = max(
        0, maps:get(awaited_external, S, 0) - length([J || J = #{service := false} <- Remote])
    ),
    Busy = maps:get(busy, S, false),
    {observation, maps:get(kernel, S), Build, maps:get(port, S) =/= none andalso not Busy, Stale,
        Count, JobIds, job_summaries(BgCells, BgIds, Jobs, Remote), Unlisted, Busy}.

%% A kernel on record that did not answer this attach and was not proved
%% gone: the session gets it at once, reattaching, and the attach goes on in
%% the background.
unreachable(S = #{port := Port}, Parent, Ref, Reason) ->
    close_port(Port),
    log({kernel_unreachable_at_attach, maps:get(kernel, S), Reason}),
    detached_start(S#{port => none}, Parent, Ref).

%% A local kernel that accepted the attach but sent no hello: one whose process
%% is gone is gone, a stopped one is unreachable, and a busy one is handed to
%% the session as is, its hello still awaited on this connection.
no_hello_at_attach(S, Parent, Ref) ->
    case held_up(S) of
        gone ->
            startup_fail(S, Parent, Ref, lost);
        stopped ->
            unreachable(S, Parent, Ref, stopped);
        busy ->
            log({kernel_busy_at_attach, maps:get(kernel, S)}),
            started(await_hello(S#{busy => true}), Parent, Ref)
    end.

detached_start(S, Parent, Ref) ->
    started(lost_at(reattach_later(S)), Parent, Ref).

startup_fail(S, Parent, Ref, Error0) ->
    Error = with_log_tail(S, Error0),
    log({kernel_startup_failed, maps:get(kernel, S), Error}),
    reap_start(S#{lost => Error0 =:= lost}),
    Parent ! {Ref, {error, Error}}.

%% A local kernel's stderr goes to kernel.log until its own capture starts,
%% so a traceback at startup is there and nowhere else.
read_log(#{remote := none, run_dir := RunDir}) ->
    case file:read_file(filename:join(RunDir, <<"kernel.log">>)) of
        {ok, Log} when byte_size(Log) > 0 -> {ok, log_tail(Log)};
        _ -> error
    end;
read_log(_) ->
    error.

with_log_tail(S, {unavailable, Message}) ->
    case read_log(S) of
        {ok, Tail} -> {unavailable, <<Message/binary, ": ", Tail/binary>>};
        error -> {unavailable, Message}
    end;
with_log_tail(_, Error) ->
    Error.

death_note(S) ->
    case read_log(S) of
        {ok, Tail} ->
            Lines = [string:trim(L) || L <- binary:split(Tail, [<<"\n">>, <<"\r\n">>], [global])],
            NonEmpty = [L || L <- Lines, L =/= <<>>],
            Picked =
                case
                    [
                        L
                     || L <- NonEmpty,
                        binary:match(L, [<<"Fatal Python error:">>, <<"received SIG">>]) =/= nomatch
                    ]
                of
                    [_ | _] = Fatal -> lists:last(Fatal);
                    [] when NonEmpty =/= [] -> lists:last(NonEmpty);
                    [] -> <<>>
                end,
            case Picked of
                <<>> -> none;
                _ -> {some, 'albedo@text_scalars':take(Picked, 200)}
            end;
        error ->
            none
    end.

%% The last lines of the log that fit in LOG_TAIL bytes, as valid text.
log_tail(Log) ->
    Size = byte_size(Log),
    Tail =
        case Size > ?LOG_TAIL of
            true ->
                Cut = binary:part(Log, Size - ?LOG_TAIL, ?LOG_TAIL),
                case binary:split(Cut, <<"\n">>) of
                    [_, Rest] -> Rest;
                    [Rest] -> Rest
                end;
            false ->
                Log
        end,
    case unicode:characters_to_binary(string:trim(Tail)) of
        Text when is_binary(Text) -> Text;
        _ -> <<"(kernel.log is not text)">>
    end.

%% Save is {some, Source} to save the cell with the frame that executes it.
execute(Pid, Id, Data, Timeout, Save) -> call(Pid, {execute, Id, Data, Timeout, Save}).

%% Background jobs whose groups are still owned: local job groups plus the
%% remote jobs the remote plugin reported through "jobs" frames, plus running
%% cells. A released kernel would end them, so the idle sweep keeps it alive.
live_work(Pid) ->
    cached_call(Pid, live_work, fun() -> {error, nil} end).

%% Whether the kernel holds more than its memory cap: the session recycles
%% such a kernel when it rests, even where the pool would keep it resident.
bloated(Pid) ->
    cached_call(Pid, bloated, fun() -> false end).

job_count(Pid) ->
    case cached_call(Pid, job_count, fun() -> call(Pid, job_count) end) of
        {ok, Count} when is_integer(Count), Count >= 0 -> Count;
        _ -> 0
    end.
stop_job(Pid, Id) ->
    case call(Pid, {stop_job, Id}) of
        ok -> {ok, nil};
        {error, not_found} -> {error, <<"job not found">>};
        {error, Reason} when is_binary(Reason) -> {error, Reason};
        {error, Reason} -> {error, detail(Reason)};
        _ -> {error, <<"could not stop job">>}
    end.
%% The kernel's job book as the kernel's own JSON reply: every job it knows,
%% finished ones included, or one page of a job's output (`Offset` is `none`
%% for the page that ends it).
job_list(Pid) -> ask(Pid, <<"job_list">>, #{}).
job_read(Pid, Id, Offset, Limit) ->
    Fields = #{job => Id, limit => Limit},
    ask(
        Pid,
        <<"job_read">>,
        case Offset of
            none -> Fields;
            {some, At} -> Fields#{offset => At}
        end
    ).
%% A cell whose call a restart lost: the kernel's done frame for it, after
%% backgrounding it if it still runs, as the kernel's own JSON reply. Claims
%% share the deadline the last `open_claims` set, so one recovery waits at
%% most CLAIM_TIMEOUT however many calls it answers.
open_claims(Pid) -> call(Pid, open_claims).
cell_claim(Pid, Id) -> ask(Pid, <<"cell_claim">>, #{cell => Id}, claims).

%% How long a claim asked at Now may wait: what is left before ClaimsBy.
claim_wait(ClaimsBy, Now) when ClaimsBy > Now -> {ok, ClaimsBy - Now};
claim_wait(_, _) -> expired.

%% The result a claim answered too late carries, when the cell had ended: a
%% backgrounded one is journaled by the kernel's own cells.finish later.
late_claim(#{
    <<"type">> := <<"cell_claim">>, <<"done">> := #{<<"id">> := Id, <<"status">> := Status} = Done
}) when
    Status =/= <<"backgrounded">>
->
    {finish, Id, Done};
late_claim(_) ->
    none.

ask(Pid, Kind, Fields) -> ask(Pid, Kind, Fields, ?ASK_TIMEOUT).

ask(Pid, Kind, Fields, Timeout) ->
    case call(Pid, {ask, Kind, Fields, Timeout}) of
        {ok, Reply} when is_binary(Reply) -> {ok, Reply};
        {error, Reason} when is_binary(Reason) -> {error, Reason};
        {error, Reason} -> {error, detail(Reason)};
        _ -> {error, <<"could not ask the kernel">>}
    end.
events(Pid) ->
    case call(Pid, events) of
        {ok, Events} -> Events;
        _ -> []
    end.
interrupt(Pid) ->
    Pid ! interrupt,
    nil.

%% Typed for the caller: ok when every group is verifiably gone, otherwise the
%% groups that survived, so a reset can report what it could not end.
stop(Pid) ->
    case call(Pid, stop) of
        ok -> {ok, nil};
        {error, Report} when is_binary(Report) -> {error, Report};
        {error, lost} -> {error, <<"kernel lost before its processes could be supervised">>};
        Other -> {error, detail(Other)}
    end.

%% Supervise the recorded identities directly, without attaching, staging a
%% bundle, executing a host call, or starting a replacement namespace.
stop_jobs(Pid) ->
    case call(Pid, stop_jobs) of
        {ok, Jobs} -> {ok, Jobs};
        {error, Reason} -> {error, detail(Reason)};
        Other -> {error, detail(Other)}
    end.

stop_recorded({record, _Session, _Kernel, _Token, RunDir, _Cwd, _Modules, _OutSeq, Owned}, Remote) ->
    {Target, Groups} = owned(Owned),
    case Target of
        none ->
            {error, <<"recorded kernel has no verified process identity">>};
        _ ->
            S = #{remote => Remote, run_dir => RunDir},
            Targets = [target_spec(<<"kernel">>, Target) | job_specs(Groups)],
            case verdict(supervise(S, Targets, ?TERM_MS, ?KILL_MS)) of
                ok ->
                    remove_run_dir(S),
                    {ok, nil};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

%% Let go of the kernel without ending it: the bridge closes, the kernel keeps
%% its namespace and jobs, and a later start in attach mode picks it up again.
detach(Pid) ->
    _ = call(Pid, detach),
    nil.

%% A session's actor registers a closure to run when this kernel's job facts
%% change. The port owner sees every job frame, so a watching client learns a
%% job started or ended here, without the daemon observing the kernel on a
%% timer. The closure notifies; it never reads the kernel back.
%% A watcher of another shape is inert rather than fatal: the registry only
%% calls a closure of the arity it was asked for.
watch(Pid, Watcher) ->
    albedo_registry:register(albedo_kernel_watch, Pid, Watcher),
    nil.

%% A kernel handle the session dropped: nothing will publish its facts again.
unwatch(Pid) ->
    albedo_registry:forget(albedo_kernel_watch, Pid),
    nil.

alive(Pid) -> is_process_alive(Pid).

%% The native reason the kernel should be swapped, or none while current.
stale(Pid) ->
    case call(Pid, stale) of
        {error, lost} -> none;
        Reply -> Reply
    end.

%% Last complete owner observation, even while the owner persists a host call.
observation(Pid) ->
    cached_call(Pid, observation, fun() -> observation_call(Pid) end).

cached_call(Pid, Request, Fallback) ->
    Key = albedo_kernel_observation_table,
    case process_info(Pid, {dictionary, Key}) of
        {{dictionary, Key}, Table} when is_reference(Table) ->
            try ets:lookup(Table, Request) of
                [{Request, Value}] -> Value;
                _ -> Fallback()
            catch
                error:badarg -> Fallback()
            end;
        _ ->
            Fallback()
    end.

observation_call(Pid) ->
    Alias = alias(),
    Mon = monitor(process, Pid),
    Pid ! {call, Alias, Mon, observation},
    Result =
        receive
            {Mon, Observed} -> {ok, Observed};
            {'DOWN', Mon, process, Pid, _} -> {error, nil}
        after 1000 -> {error, nil}
        end,
    unalias(Alias),
    demonitor(Mon, [flush]),
    Result.

%% The daemon found a reason the kernel no longer fits (a changed module set).
mark_stale(Pid, Reason) ->
    _ = call(Pid, {mark_stale, Reason}),
    nil.

%% The kernel's own process id, as it declared it at the handshake.
os_pid(Pid) ->
    case cached_call(Pid, os_pid, fun() -> call(Pid, os_pid) end) of
        {ok, OsPid} when is_integer(OsPid), OsPid > 1 -> {ok, OsPid};
        _ -> {error, nil}
    end.

call(Pid, Request) ->
    Mon = monitor(process, Pid),
    Pid ! {call, self(), Mon, Request},
    receive
        {Mon, Result} ->
            demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, _} ->
            {error, lost}
    end.

%% Swap the live host RPC closure: a refreshed extension snapshot rebinds the
%% routes Python reaches without restarting the kernel. A host call already in
%% flight finishes on the closure it captured; the swap lands between calls.
rebind(Pid, Host) when is_function(Host, 2) -> call(Pid, {rebind, Host}).

loop(S0) ->
    S = arm_probe(S0),
    #{port := Port, active := Active} = S,
    receive
        {call, From, Ref, {execute, Id, Data, Timeout, Save}} when Active =:= none ->
            Timer = albedo_clock:send_after(Timeout, self(), {deadline, Ref}),
            Caller = monitor(process, From),
            Cell =
                case Save of
                    {some, Source} -> {some, {Id, Source}};
                    none -> none
                end,
            S1 = (send_encoded(Data, S, Cell))#{active => {From, Ref, Timer, Caller, Id}},
            loop(starting(Id, Data, Timeout, S1));
        {call, From, Ref, {execute, _, _, _, _}} ->
            From ! {Ref, {error, busy}},
            loop(S);
        {call, From, Ref, os_pid} ->
            %% A remote kernel's pid means nothing to this machine's ps.
            Reply = os_pid_value(S),
            From ! {Ref, Reply},
            loop(S);
        {call, From, Ref, job_count} ->
            Count = job_count_value(S),
            From ! {Ref, {ok, Count}},
            loop(S);
        {call, From, Ref, observation} ->
            From ! {Ref, observation_value(S)},
            loop(S);
        {call, From, Ref, {stop_job, Id}} ->
            Jobs = maps:get(groups, S),
            case maps:get(Id, Jobs, none) of
                none ->
                    Remote = maps:get(external_jobs, S, []),
                    InRemote = [Job || Job = #{id := Listed} <- Remote, Listed =:= Id] =/= [],
                    InCells = lists:any(
                        fun(#{id := CellId}) -> CellId =:= Id end, background_cells(S)
                    ),
                    case InRemote orelse InCells of
                        false ->
                            From ! {Ref, {error, not_found}},
                            loop(S);
                        true when Port =:= none ->
                            From ! {Ref, {error, <<"kernel is unreachable">>}},
                            loop(S);
                        true ->
                            Timer = albedo_clock:send_after(
                                ?REMOTE_STOP_TIMEOUT, self(), {stop_timeout, Id, Ref}
                            ),
                            Caller = monitor(process, From),
                            Stopping = maps:get(stopping, S, #{}),
                            Waiters = maps:get(Id, Stopping, []),
                            S1 = send(#{type => <<"job_stop">>, id => Id}, S),
                            loop(S1#{
                                stopping => Stopping#{Id => [{From, Ref, Timer, Caller} | Waiters]}
                            })
                    end;
                Group ->
                    Reply = verdict(
                        supervise(
                            S, [target_spec(<<"job ", Id/binary>>, Group)], ?TERM_MS, ?KILL_MS
                        )
                    ),
                    From ! {Ref, Reply},
                    loop(S)
            end;
        {call, From, Ref, {ask, _, _, _}} when Port =:= none ->
            From ! {Ref, {error, <<"kernel is unreachable">>}},
            loop(S);
        {call, From, Ref, open_claims} ->
            From ! {Ref, nil},
            loop(S#{claims_by => erlang:monotonic_time(millisecond) + ?CLAIM_TIMEOUT});
        {call, From, Ref, {ask, Kind, Fields, claims}} ->
            case claim_wait(maps:get(claims_by, S, 0), erlang:monotonic_time(millisecond)) of
                {ok, Left} -> self() ! {call, From, Ref, {ask, Kind, Fields, Left}};
                expired -> From ! {Ref, {error, <<"the recovery's claim deadline passed">>}}
            end,
            loop(S);
        {call, From, Ref, {ask, Kind, Fields, Timeout}} ->
            %% The caller is not monitored: a dead caller only costs a reply nobody reads.
            Rid = <<"ask-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
            Timer = albedo_clock:send_after(Timeout, self(), {ask_timeout, Rid}),
            S1 = send(Fields#{type => Kind, id => Rid}, S),
            loop(S1#{asking => (maps:get(asking, S1, #{}))#{Rid => {From, Ref, Timer}}});
        {call, From, Ref, {rebind, Host}} when is_function(Host, 2) ->
            From ! {Ref, {ok, nil}},
            loop(S#{host => Host});
        {call, From, Ref, events} ->
            From ! {Ref, {ok, lists:reverse(maps:get(events, S))}},
            loop(S#{events => []});
        {call, From, Ref, stale} ->
            Reply =
                case S of
                    #{stale := none} -> none;
                    #{stale := Stale} -> {some, Stale}
                end,
            From ! {Ref, Reply},
            loop(S);
        {call, From, Ref, {mark_stale, Reason}} ->
            Next =
                case S of
                    #{stale := none} -> publish_observation(S#{stale => Reason});
                    _ -> S
                end,
            From ! {Ref, nil},
            loop(Next);
        {call, From, Ref, stop_jobs} ->
            case shutdown_state(S, ?TERM_MS, ?KILL_MS) of
                {ok, _, Jobs} ->
                    From ! {Ref, {ok, lists:sublist(lists:sort(maps:keys(Jobs)), 200)}},
                    nil;
                {{error, Reason}, Retained, _} ->
                    From ! {Ref, {error, Reason}},
                    loop(notice(S, Retained))
            end;
        {call, From, Ref, stop} ->
            case shutdown_state(S, ?TERM_MS, ?KILL_MS) of
                {ok, _, _} ->
                    From ! {Ref, ok},
                    nil;
                {{error, Reason}, Retained, _} ->
                    From ! {Ref, {error, Reason}},
                    loop(notice(S, Retained))
            end;
        {call, From, Ref, detach} ->
            close_port(Port),
            From ! {Ref, ok},
            nil;
        interrupt ->
            loop(interrupt_active(S, <<"cancelled">>));
        {deadline, Ref} ->
            case Active of
                {_, Ref, _, _, _} when Port =:= none; map_get(busy, S) =:= true ->
                    %% Nobody can hear the cell right now. It keeps running; the
                    %% interrupt waits in the outbox (or the busy kernel's socket)
                    %% and its result is journaled when it arrives.
                    loop(answer_detached(interrupt_active(S, <<"deadline">>)));
                {_, Ref, _, _, _} ->
                    loop(interrupt_active(S, <<"deadline">>));
                _ ->
                    loop(S)
            end;
        {kill, Ref} ->
            case Active of
                {_, Ref, _, _, _} when Port =:= none; map_get(busy, S) =:= true ->
                    loop(answer_detached(S));
                %% The kernel could not even answer a probe: the caller is told
                %% why, and what to expect, rather than that the kernel is lost.
                {_, Ref, _, _, Id} when map_get(unresponsive, S) =/= false ->
                    wedged({deadline, Id}, S);
                {From, Ref, _, Caller, _} ->
                    %% A forced stop loses the execution; its groups are supervised
                    %% before the caller is answered, so the kernel is gone by then.
                    demonitor(Caller, [flush]),
                    report(escalated, shutdown(S, ?ESCALATE_TERM_MS, ?ESCALATE_KILL_MS)),
                    From ! {Ref, {error, lost}};
                _ ->
                    loop(S)
            end;
        {Port, {data, Data}} when Port =/= none, byte_size(Data) =< 8388608 ->
            case wire(Data, S) of
                {frame, #{<<"type">> := <<"done">>, <<"restart">> := true} = Done, S1} ->
                    restart(Done, S1);
                {frame, Frame, S1} ->
                    loop(notice(S1, handle_frame(Frame, S1)));
                {hello, Hello, S1} ->
                    loop(notice(S1, hello(Hello, S1)));
                {pong, Seq, S1} ->
                    loop(probe_answered(Seq, S1));
                {refused, Reason, S1} ->
                    log({kernel_refused_attach, Reason}),
                    abandon(S1);
                {skip, S1} ->
                    loop(S1);
                invalid ->
                    abandon(S)
            end;
        {Port, {data, _}} when Port =/= none -> abandon(S);
        {Port, {exit_status, Status}} when Port =/= none -> bridge_lost(S, Status);
        probe ->
            case probe_tick(S#{probe_timer => none}) of
                wedged -> wedged;
                S1 -> loop(notice(S, S1))
            end;
        {backstop, Id, Token} ->
            loop(backstop(Id, Token, S));
        {backstop_kill, Id, Token} ->
            case maps:get(running, S) of
                #{Id := #{timer := Token}} -> wedged({deadline, Id}, S);
                %% It ended between the interrupt and now, or went to the
                %% background again since: nothing to do.
                _ -> loop(S)
            end;
        {reattach, Token} when Port =:= none, map_get(reattach, S) =:= Token ->
            reattach(S#{reattach => none});
        {hello_timeout, Port} when Port =/= none, map_get(greeted, S) =:= false -> no_hello(S);
        flush_ack ->
            loop(flush_ack(S));
        {host_reply, Id, Reply} ->
            loop(host_reply(Id, Reply, S));
        {ask_timeout, Rid} ->
            case maps:take(Rid, maps:get(asking, S, #{})) of
                error ->
                    loop(S);
                {{From, Ref, _}, Rest} ->
                    From ! {Ref, {error, <<"the kernel did not answer in time">>}},
                    loop(S#{asking => Rest})
            end;
        {stop_timeout, Id, Ref} ->
            Stopping = maps:get(stopping, S, #{}),
            case maps:get(Id, Stopping, []) of
                [] ->
                    loop(S);
                Waiters ->
                    case lists:partition(fun({_, R, _, _}) -> R =:= Ref end, Waiters) of
                        {[], _} ->
                            loop(S);
                        {[{From, Ref, _Timer, Caller}], Remaining} ->
                            demonitor(Caller, [flush]),
                            From !
                                {Ref, {error, <<"remote job stop was not confirmed after 15s">>}},
                            NewStopping =
                                case Remaining of
                                    [] -> maps:remove(Id, Stopping);
                                    _ -> Stopping#{Id => Remaining}
                                end,
                            loop(S#{stopping => NewStopping})
                    end
            end;
        {'DOWN', Caller, process, _, _} ->
            case maps:get(owner, S, none) of
                Caller ->
                    abandon(S);
                _ ->
                    case Active of
                        {_, _, _, Caller, _} ->
                            loop(interrupt_active(S, <<"cancelled">>));
                        _ ->
                            case remove_stop_caller(Caller, S) of
                                {found, S1} -> loop(S1);
                                not_found -> abandon(S)
                            end
                    end
            end;
        _ ->
            loop(S)
    after albedo_clock:delay(100) ->
        %% Drop frame decoding and host-call garbage after a quiet burst.
        erlang:hibernate(?MODULE, loop, [S])
    end.

%% The bridge went away. Status 3 says the kernel is gone too; anything else
%% is a dropped connection, and the kernel is attached again.
bridge_lost(S, ?GONE) ->
    case gone(S) of
        true -> abandon(notice(S, S#{port => none, exited => true, lost => true}));
        false -> bridge_lost(S, refused)
    end;
bridge_lost(S, _) ->
    Lost = lost_at(reattach_later(S#{port => none, busy => false})),
    loop(notice(S, Lost)).

%% Arms the one reattach timer. Only the message carrying the latest token is
%% acted on, so a timer armed for an earlier loss cannot spend a later try.
reattach_later(S) ->
    Token = make_ref(),
    albedo_clock:send_after(backoff(S), self(), {reattach, Token}),
    S#{reattach => Token}.

%% When a remote kernel's connection dropped, its grace started at the
%% latest: once that has surely passed, the kernel has ended itself.
lost_at(S = #{remote := none}) ->
    S;
lost_at(S = #{give_up := none, grace := Grace}) ->
    S#{give_up => erlang:monotonic_time(millisecond) + (Grace + ?GRACE_MARGIN_S) * 1000};
lost_at(S) ->
    S.

%% A host out of reach is asked less often than a local bridge that died.
backoff(#{retries := Tries, remote := none}) -> min(?REATTACH_MAX_MS, 50 bsl min(Tries, 10));
backoff(#{retries := Tries}) -> min(?REMOTE_REATTACH_MAX_MS, 50 bsl min(Tries, 10)).

reattach(S = #{remote := {some, _}, give_up := GiveUp}) when is_integer(GiveUp) ->
    case erlang:monotonic_time(millisecond) >= GiveUp of
        true -> expire(S);
        false -> attach_again(S)
    end;
%% Out of tries without proof the kernel is gone: its record becomes an
%% orphan, so the session's next open boots a fresh kernel and the
%% maintenance sweep ends this one at the idle limit.
reattach(S = #{retries := Tries}) when Tries >= ?REATTACH_TRIES ->
    log({kernel_unreachable, maps:get(kernel, S), link_orphan(S)}),
    release(S),
    nil;
reattach(S) ->
    attach_again(S).

%% A remote kernel unreachable for longer than its grace has exited by itself
%% and reaped its own jobs: forget it without reaching for the host again.
expire(S) ->
    link_forget(release(S)),
    nil.

%% Stop owning the kernel without touching it: a waiting cell hears it is lost.
release(S) ->
    case maps:get(active, S) of
        {From, Ref, Timer, Caller, _} ->
            erlang:cancel_timer(Timer),
            demonitor(Caller, [flush]),
            From ! {Ref, {error, lost}};
        none ->
            ok
    end,
    S.

attach_again(S = #{retries := Tries}) ->
    case open_bridge(S, attach) of
        {ok, S1} ->
            loop(notice(S, await_hello(S1#{retries => Tries + 1})));
        {error, Reason} ->
            log({bridge_failed, detail(Reason)}),
            loop(reattach_later(S#{retries => Tries + 1}))
    end.

%% No hello on an open local connection. A kernel whose process is gone is let
%% go as one the bridge found gone; a stopped one counts as a failed try, so
%% its tries run out; a busy one (a long call holding the GIL, say) is waited
%% for on this connection without spending tries, since ending it would lose
%% its computation. Reset is what replaces a kernel that never comes back.
no_hello(S = #{port := Port}) ->
    case held_up(S) of
        gone ->
            close_port(Port),
            bridge_lost(S, ?GONE);
        stopped ->
            close_port(Port),
            bridge_lost(S, no_hello);
        busy ->
            loop(notice(S, await_hello(S#{busy => true})))
    end.

%% Whether "no kernel there" is proof. A local kernel whose process is still
%% there is not gone: macOS refuses a connect once a kernel that stopped
%% accepting has a full backlog, which Linux does not refuse.
gone(#{remote := none, target := #{pid := Pid}}) when is_integer(Pid), Pid > 1 ->
    process_state(Pid) =:= gone;
gone(_) ->
    true.

%% What the recorded process is doing: gone, stopped (stopped or a zombie),
%% or busy (anything else, including a state that could not be read).
held_up(#{target := #{pid := Pid}}) when is_integer(Pid), Pid > 1 ->
    case process_state(Pid) of
        gone -> gone;
        State when State =:= $T; State =:= $t; State =:= $Z -> stopped;
        _ -> busy
    end;
held_up(_) ->
    busy.

%% The process state letter, from /proc on Linux and ps elsewhere.
process_state(Pid) ->
    case file:read_file("/proc/" ++ integer_to_list(Pid) ++ "/stat") of
        {ok, Stat} ->
            %% The command name in parentheses may itself hold spaces or ")".
            [_, After] = string:split(Stat, <<")">>, trailing),
            case string:trim(After, leading) of
                <<State, _/binary>> -> State;
                _ -> unknown
            end;
        {error, enoent} ->
            case filelib:is_dir("/proc/self") of
                true -> gone;
                false -> ps_state(Pid)
            end;
        {error, _} ->
            unknown
    end.

ps_state(Pid) ->
    case ps(["-o", "state=", "-p", integer_to_list(Pid)]) of
        {ok, Output} ->
            case string:trim(Output) of
                <<State, _/binary>> -> State;
                _ -> unknown
            end;
        Other ->
            Other
    end.

%% ps's output for these arguments; gone when it lists no such process.
ps(Args) ->
    try
        open_port(
            {spawn_executable, "/bin/ps"},
            [binary, exit_status, hide, stderr_to_stdout, {args, Args}]
        )
    of
        Port -> ps_answer(Port, <<>>)
    catch
        _:_ -> unknown
    end.

ps_answer(Port, Output) ->
    receive
        {Port, {data, Data}} -> ps_answer(Port, <<Output/binary, Data/binary>>);
        {Port, {exit_status, 0}} -> {ok, Output};
        {Port, {exit_status, _}} -> gone
    after ?HELPER_WAIT ->
        close_port(Port),
        unknown
    end.

%% A local kernel greets at once; one that does not is looked at again after
%% the longest backoff. A remote attach waits on ssh.
await_hello(S = #{remote := none, port := Port}) ->
    albedo_clock:send_after(?REATTACH_MAX_MS, self(), {hello_timeout, Port}),
    S;
await_hello(S) ->
    S.

hello_deadline(#{remote := none, greeted := false, hello_by := By}, attach, Deadline) ->
    min(By, Deadline);
hello_deadline(_, _, Deadline) ->
    Deadline.

%% One message from the bridge, decoded and unwrapped.
wire(Data, S) ->
    case
        try
            json:decode(Data)
        catch
            _:_ -> invalid
        end
    of
        #{<<"seq">> := Seq, <<"frame">> := Frame} = Envelope when is_integer(Seq), is_map(Frame) ->
            S1 = acknowledged(Envelope, S),
            case Seq > maps:get(in, S1) of
                true -> {frame, Frame, schedule_ack(S1#{in => Seq})};
                false -> {skip, schedule_ack(S1)}
            end;
        #{<<"ack">> := _} = Envelope ->
            {skip, acknowledged(Envelope, S)};
        #{<<"pong">> := Seq} when is_integer(Seq) -> {pong, Seq, S};
        #{<<"hello">> := Hello} when is_map(Hello) -> {hello, Hello, S};
        #{<<"bridge">> := #{<<"bundle">> := Bundle}} ->
            {skip, S#{bundle => Bundle}};
        #{<<"refused">> := Reason} ->
            {refused, Reason, S};
        _ ->
            invalid
    end.

%% The kernel has everything up to Ack. The next frame the outbox saves drops
%% those from it in the same commit; until then they would only be resent,
%% and the kernel drops frames it has seen.
acknowledged(#{<<"ack">> := Ack}, S = #{kack := Seen}) when is_integer(Ack), Ack > Seen ->
    S#{kack => Ack};
acknowledged(_, S) ->
    S.

schedule_ack(S = #{flush := none}) ->
    S#{flush => albedo_clock:send_after(?ACK_DELAY, self(), flush_ack)};
schedule_ack(S) ->
    S.

flush_ack(S = #{in := In, acked := Acked}) when In > Acked ->
    write(S, json:encode(#{ack => In})),
    S#{acked => In, flush => none};
flush_ack(S) ->
    S#{flush => none}.

%% A (re)attach answered: drop what the kernel already has, resend the rest,
%% and take its word for its identity and the jobs it still owns.
hello(Hello, S0) ->
    %% A kernel that greets can run Python: a probe it owed is forgiven.
    Acked = skew(
        Hello,
        acknowledged(
            Hello,
            probe_reset(S0#{
                retries => 0,
                give_up => none,
                greeted => true,
                busy => false,
                kernel_bundle => maps:get(<<"bundle">>, Hello, none)
            })
        )
    ),
    %% Replies to replayable calls are never saved, so the stored last seq can
    %% lag what the kernel has seen; numbering on from it would make the
    %% kernel drop the next frames as repeats.
    S = Acked#{out => max(maps:get(out, Acked), maps:get(kack, Acked))},
    case S of
        %% Frames written for another protocol mean nothing to this kernel:
        %% they are dropped, not replayed, and the kernel is swapped out.
        #{stale := protocol} ->
            link_ack(S, maps:get(out, S));
        #{kack := Ack} ->
            [write_envelope(S, Seq, Frame) || {Seq, Frame} <- link_pending(S), Seq > Ack]
    end,
    Target = target_of(Hello),
    link_record(S, #{
        <<"pid">> => maps:get(pid, Target),
        <<"pgid">> => maps:get(pgid, Target),
        <<"leader">> => maps:get(leader, Target),
        <<"epoch">> => maps:get(<<"epoch">>, Hello, 0)
    }),
    Jobs = [Job || Job <- maps:get(<<"jobs">>, Hello, []), is_map(Job)],
    S1 = lists:foldl(
        fun track/2,
        S#{
            target => Target,
            quiescent => maps:get(<<"quiescent">>, Hello, false) =:= true,
            bloated => maps:get(<<"bloated">>, Hello, false) =:= true
        },
        Jobs
    ),
    Cells =
        case maps:get(<<"cells">>, Hello, 0) of
            N when is_integer(N), N >= 0 -> N;
            _ -> 0
        end,
    BgCells = parse_background_cells(maps:get(<<"background_cells">>, Hello, [])),
    External = maps:get(<<"external">>, Hello, 0),
    %% A kernel from before awaited counts says none of its remote jobs wake it.
    Awaited = maps:get(<<"awaited_external">>, Hello, 0),
    case
        is_integer(External) andalso External >= 0 andalso is_integer(Awaited) andalso Awaited >= 0
    of
        true ->
            S1#{
                external => External,
                awaited_external => Awaited,
                external_jobs => remote_jobs(maps:get(<<"external_jobs">>, Hello, [])),
                cells => Cells,
                background_cells => BgCells
            };
        false ->
            S1#{cells => Cells, background_cells => BgCells}
    end.

%% A kernel speaking another protocol, or running another bundle than the
%% bridge that reached it, is stale: the session swaps it at its next idle
%% moment (kernel.upgrade). A protocol difference outranks a bundle one.
skew(Hello, S = #{stale := Stale}) ->
    Protocol = maps:get(<<"protocol">>, Hello, none),
    Bundle = maps:get(<<"bundle">>, Hello, none),
    Found =
        if
            Protocol =/= ?PROTOCOL -> protocol;
            Bundle =/= map_get(bundle, S) -> bundle;
            true -> none
        end,
    case Found of
        none ->
            S;
        _ ->
            log({kernel_skew, maps:get(kernel, S), Found, Protocol, Bundle}),
            S#{
                stale =>
                    case Stale of
                        protocol -> protocol;
                        _ -> Found
                    end
            }
    end.

handle_frame(
    #{<<"type">> := <<"done">>, <<"id">> := Id} = Done,
    S = #{active := {From, Ref, Timer, Caller, Id}}
) ->
    erlang:cancel_timer(Timer),
    demonitor(Caller, [flush]),
    From ! {Ref, {ok, iolist_to_binary(json:encode(Done))}},
    ended(Id, Done, S#{active => none});
handle_frame(
    #{<<"type">> := <<"done">>, <<"id">> := Id} = Done, S = #{host := Host, running := Running}
) when
    Id =/= <<"snapshot">>, Id =/= <<"restore">>
->
    %% A result nobody waits for any more: the caller gave up while the kernel
    %% was out of reach, or was answered here while the kernel could not say
    %% anything. Journal it, so the retained cell shows what happened; a cell
    %% backgrounded here also gets the wake the kernel sends for its own.
    Wake =
        case {Running, Done} of
            {#{Id := #{synthesized := true, summary := Summary}}, #{<<"status">> := Status}} when
                Status =/= <<"backgrounded">>
            ->
                [{Id, Status, maps:get(<<"duration">>, Done, 0.0), Summary, <<>>}];
            _ ->
                []
        end,
    spawn(fun() ->
        host_call(Host, <<"cells.finish">>, #{<<"id">> => Id, <<"outcome">> => Done}),
        announce(Host, Wake)
    end),
    ended(Id, Done, S);
handle_frame(#{<<"type">> := <<"job_stop">>, <<"id">> := Id} = Message, S) ->
    Stopping = maps:get(stopping, S, #{}),
    case maps:take(Id, Stopping) of
        error ->
            S;
        {Waiters, Rest} ->
            Reply =
                case maps:get(<<"ok">>, Message, false) of
                    true ->
                        ok;
                    false ->
                        case maps:get(<<"error">>, Message, <<"could not stop remote job">>) of
                            Err when is_binary(Err) -> {error, Err};
                            Err -> {error, detail(Err)}
                        end
                end,
            lists:foreach(
                fun({From, Ref, Timer, Caller}) ->
                    erlang:cancel_timer(Timer),
                    demonitor(Caller, [flush]),
                    From ! {Ref, Reply}
                end,
                Waiters
            ),
            S#{stopping => Rest}
    end;
handle_frame(#{<<"type">> := Kind, <<"id">> := Rid} = Message, S) when
    Kind =:= <<"job_list">>; Kind =:= <<"job_read">>; Kind =:= <<"cell_claim">>
->
    case maps:take(Rid, maps:get(asking, S, #{})) of
        %% Answered after its deadline. The turn took the stand-in, so a
        %% result the claim carries goes to the journal, as an unclaimed done would.
        error ->
            case late_claim(Message) of
                {finish, Id, Done} ->
                    Host = maps:get(host, S),
                    spawn(fun() ->
                        host_call(Host, <<"cells.finish">>, #{<<"id">> => Id, <<"outcome">> => Done})
                    end);
                none ->
                    ok
            end,
            S;
        {{From, Ref, Timer}, Rest} ->
            erlang:cancel_timer(Timer),
            Reply = maps:without([<<"type">>, <<"id">>], Message),
            From ! {Ref, {ok, iolist_to_binary(json:encode(Reply))}},
            S#{asking => Rest}
    end;
handle_frame(#{<<"type">> := <<"call">>, <<"id">> := Id} = Message, S0 = #{calls := Calls}) ->
    S = finished_call(Message, S0),
    Replayable = replayable(Message),
    case maps:is_key(Id, Calls) of
        %% Already running here: its reply reaches the kernel through the outbox.
        true ->
            S;
        %% It answers a resend the way it answered the first: run it again.
        false when Replayable -> handle_call(Id, Message, true, S);
        false ->
            case link_call(S, Id) of
                answered ->
                    S;
                unknown ->
                    host_reply(
                        Id,
                        host_error(
                            <<"unknown">>,
                            <<"albedo restarted while this call ran; its outcome is unknown">>
                        ),
                        S
                    );
                fresh ->
                    handle_call(Id, Message, false, S)
            end
    end;
handle_frame(#{<<"type">> := <<"job">>} = Message, S) ->
    journal(Message, track(Message, S));
handle_frame(#{<<"type">> := <<"cells">>, <<"live">> := Live} = Message, S) when
    is_integer(Live), Live >= 0
->
    %% No live cell means every backgrounded one ended, however it reported it.
    {Running, BgCells} =
        case Live of
            0 ->
                {#{}, []};
            _ ->
                {
                    maps:get(running, S),
                    case maps:find(<<"background_cells">>, Message) of
                        {ok, Items} -> parse_background_cells(Items);
                        error -> maps:get(background_cells, S, [])
                    end
                }
        end,
    S#{
        cells => Live,
        running => Running,
        background_cells => BgCells,
        quiescent => maps:get(<<"quiescent">>, Message, false) =:= true,
        bloated => maps:get(<<"bloated">>, Message, false) =:= true
    };
handle_frame(#{<<"type">> := <<"jobs">>, <<"live">> := Live} = Message, S) when
    is_integer(Live), Live >= 0
->
    case maps:get(<<"awaited">>, Message, 0) of
        Awaited when is_integer(Awaited), Awaited >= 0 ->
            S#{
                external => Live,
                awaited_external => Awaited,
                external_jobs => remote_jobs(maps:get(<<"items">>, Message, []))
            };
        _ ->
            S#{external => Live}
    end;
handle_frame(#{<<"type">> := <<"trace">>} = Message, S) ->
    journal(Message, S);
handle_frame(Message, S) ->
    track(Message, S).

%% A watching session publishes the kernel's facts, so it is told here rather
%% than observing on a timer. Comparing the facts keeps a frame that changed
%% nothing about them (a trace, a job's command echoing back) from waking it.
notice(Before, After) ->
    case facts(Before) =:= facts(After) of
        true ->
            After;
        false ->
            Published = publish_observation(After),
            _ = albedo_registry:call(albedo_kernel_watch, self(), 0, [], ok, ok),
            Published
    end.

%% The kernel's state and the jobs it runs, as cheaply as they compare: the
%% same facts the observation reply and the session stream carry.
facts(S) ->
    {
        maps:get(port, S, none) =/= none,
        maps:get(kernel_bundle, S, none),
        maps:get(stale, S, none),
        maps:get(groups, S),
        maps:get(external, S, 0),
        maps:get(awaited_external, S, 0),
        maps:get(external_jobs, S, []),
        maps:get(cells, S, 0),
        maps:get(background_cells, S, []),
        maps:keys(maps:get(running, S, #{})),
        maps:get(quiescent, S, false),
        maps:get(bloated, S, false),
        maps:get(target, S, none),
        maps:get(busy, S, false)
    }.

%% Runs one fresh host call. A replayable one carries its call id to the
%% host, which answers a resent call the way it answered the first.
handle_call(Id, Message, Replayable, S = #{host := Host, calls := Calls}) ->
    case Message of
        #{<<"method">> := Method, <<"args">> := Args} when is_binary(Method) ->
            Parent = self(),
            Sent =
                case Replayable andalso is_map(Args) of
                    true -> Args#{<<"call">> => Id};
                    false -> Args
                end,
            %% Work requests never block interrupt/timeout handling of the kernel.
            spawn(fun() -> Parent ! {host_reply, Id, host_call(Host, Method, Sent)} end),
            S#{calls => Calls#{Id => Replayable}};
        _ ->
            host_reply(Id, host_error(<<"invalid">>, <<"invalid host request">>), S)
    end.

%% Host calls whose own commit answers a resend of the same call id the same
%% way: they need neither a claim nor a saved reply, so they cost one commit.
replayable(#{<<"method">> := <<"cells.started">>}) -> true;
replayable(_) -> false.

host_reply(Id, Reply, S = #{calls := Calls, out := Out}) ->
    Seq = Out + 1,
    Frame = iolist_to_binary([
        <<"{\"type\":\"reply\",\"id\":">>,
        json:encode(Id),
        <<",\"value\":">>,
        Reply,
        <<"}">>
    ]),
    case maps:get(Id, Calls, false) of
        %% Lost with the daemon, it is answered again when the kernel resends.
        true -> ok;
        false -> link_reply(S, Id, Seq, Frame)
    end,
    write_envelope(S, Seq, Frame),
    S#{
        calls => maps:remove(Id, Calls),
        out => Seq,
        acked => maps:get(in, S),
        kdropped => maps:get(kack, S)
    }.

%% One host call's reply, with the fixed fallback when the host itself fails to answer.
host_call(Host, Method, Args) ->
    try
        Host(Method, Args)
    catch
        _:_ -> host_error(<<"unavailable">>, <<"runtime unavailable">>)
    end.

host_error(Code, Message) ->
    'albedo@harness@rpc':reply({error, {Code, Message}}).

%% Job ownership bookkeeping shared by the main loop and the startup and
%% shutdown drains: a started job's group is recorded; a job proven gone
%% releases its group.
start_job(Message, Id, S = #{groups := Groups}) ->
    %% `started` is wall-clock milliseconds at the frame that reported the group.
    Group = maps:put(started, erlang:system_time(millisecond), group_of(Message)),
    owns(S, Groups#{Id => Group}).

gone(Id, S = #{groups := Groups}) ->
    owns(S, maps:remove(Id, Groups)).

%% The groups are recorded as they change, so a daemon that finds the kernel
%% dead after a restart can still end them.
owns(S = #{groups := Groups}, Groups) ->
    S;
owns(S, Groups) ->
    link_own(S, json:encode(maps:map(fun(_, Spec) -> maps:map(fun nil_null/2, Spec) end, Groups))),
    S#{groups => Groups}.

nil_null(_, nil) -> null;
nil_null(_, V) -> V.

%% The record's {pid, pgid, leader, groups}: the kernel's identity from its
%% last hello and the job groups it owned.
owned(Owned) ->
    M =
        try
            json:decode(Owned)
        catch
            _:_ -> #{}
        end,
    Spec = fun(Fields) ->
        maps:map(
            fun
                (_, null) -> nil;
                (_, V) -> V
            end,
            maps:with(
                [<<"pid">>, <<"pgid">>, <<"leader">>, <<"command">>, <<"service">>, <<"started">>],
                Fields
            )
        )
    end,
    Target =
        case maps:get(<<"pid">>, M, null) of
            Pid when is_integer(Pid), Pid > 1 -> target_of(Spec(M));
            _ -> none
        end,
    Groups =
        case maps:get(<<"groups">>, M, #{}) of
            G when is_map(G) ->
                #{Id => group_of(Spec(Fields)) || Id := Fields <- G, is_map(Fields)};
            _ ->
                #{}
        end,
    {Target, Groups}.

%% The newest 100 job and trace frames, what events/1 hands out.
journal(Message, S = #{events := Events}) ->
    S#{events => lists:sublist([iolist_to_binary(json:encode(Message)) | Events], 100)}.

%% Sequence, persist, and (when attached) write one frame to the kernel.
send(Message, S) -> send_encoded(iolist_to_binary(json:encode(Message)), S).

send_encoded(Frame, S) -> send_encoded(Frame, S, none).

send_encoded(Frame, S = #{out := Out}, Cell) ->
    Seq = Out + 1,
    link_persist(S, Seq, Frame, Cell),
    write_envelope(S, Seq, Frame),
    S#{out => Seq, acked => maps:get(in, S), kdropped => maps:get(kack, S)}.

write_envelope(S = #{in := In}, Seq, Frame) ->
    write(S, [
        <<"{\"seq\":">>,
        integer_to_binary(Seq),
        <<",\"ack\":">>,
        integer_to_binary(In),
        <<",\"frame\":">>,
        Frame,
        <<"}">>
    ]).

write(#{port := none}, _) -> ok;
write(#{port := Port}, Data) -> send_port(Port, Data).

interrupt_active(S = #{active := none}, _) ->
    S;
interrupt_active(S = #{active := {_, Ref, _, _, Id}}, Reason) ->
    albedo_clock:send_after(2000, self(), {kill, Ref}),
    send(#{type => <<"interrupt">>, id => Id, reason => Reason}, S).

answer_detached(S = #{active := {From, Ref, Timer, Caller, _}}) ->
    erlang:cancel_timer(Timer),
    demonitor(Caller, [flush]),
    From ! {Ref, {error, detached}},
    S#{active => none};
answer_detached(S) ->
    S.

%% ---- liveness probes, and the kernels they find wedged ----
%% (robot-docs/kernel.md, "wedges")

%% What the owner remembers of a cell it sent: its deadline, when it went,
%% its first line for the displays the kernel would have written, and
%% whether the kernel journals it (then its end is a `cells.finish` call
%% through here, never a `done` frame).
starting(Id, Data, Timeout, S = #{started := Started, cell_meta := Meta}) ->
    case
        try
            json:decode(Data)
        catch
            _:_ -> #{}
        end
    of
        #{<<"code">> := Code} = Command when is_binary(Code) ->
            Durable = maps:get(<<"durable">>, Command, false) =:= true,
            Title =
                case 'albedo@cell_title':first_line(Code) of
                    <<>> -> <<"python cell">>;
                    T -> T
                end,
            S#{
                started => Started#{
                    Id => {Timeout, erlang:monotonic_time(millisecond), first_line(Code), Durable}
                },
                cell_meta => Meta#{
                    Id => {erlang:system_time(millisecond), Title}
                }
            };
        %% a snapshot or restore: no cell to background or journal
        _ ->
            S
    end.

%% The cell's first line that is not blank or a comment (albedo_cells.first_line).
first_line(Code) ->
    Lines = [string:trim(Line) || Line <- binary:split(Code, [<<"\n">>, <<"\r\n">>], [global])],
    case [Line || Line <- Lines, Line =/= <<>>, binary:first(Line) =/= $#] of
        [Line | _] -> 'albedo@text_scalars':take(Line, 200);
        [] -> <<"python cell">>
    end.

%% A cell answered as backgrounded runs on, with its deadline kept here; any
%% other result ends the owner's interest in it.
ended(Id, #{<<"status">> := <<"backgrounded">>}, S = #{started := Started}) ->
    case maps:get(Id, Started, none) of
        {Timeout, At, Summary, Durable} ->
            backgrounded(Id, Timeout, At, Summary, Durable, false, S);
        none ->
            S
    end;
ended(Id, _, S = #{started := Started, cell_meta := Meta, running := Running}) ->
    S#{
        started => maps:remove(Id, Started),
        cell_meta => maps:remove(Id, Meta),
        running => maps:remove(Id, Running)
    }.

%% A journaled cell's end is the `cells.finish` call the kernel makes here.
finished_call(
    #{<<"method">> := <<"cells.finish">>, <<"args">> := #{<<"id">> := Id}},
    S = #{running := Running, cell_meta := Meta}
) ->
    S#{running => maps:remove(Id, Running), cell_meta => maps:remove(Id, Meta)};
finished_call(_, S) ->
    S.

%% The kernel's own deadline timer is a thread, which native code holding the
%% interpreter keeps from running, so a backgrounded cell keeps its deadline
%% here as well: past it, and a grace in which the kernel's own interrupt
%% would have landed, the owner interrupts the cell itself, and ends the
%% kernel if the cell still runs after that. The deadline is wall time, as
%% the kernel's is, and only the grace runs on the test clock, so a healthy
%% kernel always ends the cell first. A cell backgrounded here because the
%% kernel could not say so is the owner's alone: its timer is known to be
%% held, so there is no grace, and its deadline runs on the test clock as a
%% waiting cell's does.
backgrounded(
    Id,
    Timeout,
    At,
    Summary,
    Durable,
    Synthesized,
    S = #{running := Running, started := Started, cell_meta := Meta}
) ->
    Left = max(0, At + Timeout - erlang:monotonic_time(millisecond)),
    Due =
        case Synthesized of
            true -> albedo_clock:delay(Left);
            false -> Left + albedo_clock:delay(?BACKSTOP_GRACE_MS)
        end,
    {StartedAt, Title} = maps:get(Id, Meta, {erlang:system_time(millisecond), Summary}),
    Token = make_ref(),
    erlang:send_after(Due, self(), {backstop, Id, Token}),
    S#{
        running => Running#{
            Id => #{
                timeout => Timeout,
                at => At,
                started_at => StartedAt,
                summary => Summary,
                title => Title,
                durable => Durable,
                synthesized => Synthesized,
                timer => Token
            }
        },
        started => maps:remove(Id, Started)
    }.

%% Acts only on the timer the cell was last backgrounded with.
backstop(Id, Token, S = #{running := Running, port := Port}) ->
    case Running of
        #{Id := #{timer := Token}} when Port =:= none ->
            %% Out of reach: the kernel keeps running it; look again once attached.
            albedo_clock:send_after(?REATTACH_MAX_MS, self(), {backstop, Id, Token}),
            S;
        #{Id := #{timer := Token}} ->
            albedo_clock:send_after(?BACKSTOP_KILL_MS, self(), {backstop_kill, Id, Token}),
            send(#{type => <<"interrupt">>, id => Id, reason => <<"deadline">>}, S);
        _ ->
            S
    end.

%% Whether the kernel has work the probe should watch: a cell someone waits
%% for, cells it reported live, backgrounded cells kept to their deadline, or
%% a hello still owed since the daemon restarted.
watched(S) ->
    maps:get(active, S) =/= none orelse maps:get(cells, S, 0) > 0 orelse
        map_size(maps:get(running, S)) > 0 orelse maps:get(busy, S, false).

%% One probe timer at a time, only while attached with watched work. It is
%% armed on the way into every receive, so no path has to remember it; an
%% idle attached kernel costs nothing.
arm_probe(S = #{probe_timer := none, port := Port}) when Port =/= none ->
    case watched(S) of
        true -> S#{probe_timer => albedo_clock:send_after(?PROBE_MS, self(), probe)};
        false -> S
    end;
arm_probe(S) ->
    S.

%% A tick: with no ping out, send one; with one unanswered, count a miss and,
%% past the bound, read the process to say why. Returns `wedged` once the
%% kernel has been ended, when the owner is over.
probe_tick(S = #{port := none}) ->
    probe_reset(S);
probe_tick(S) ->
    case watched(S) of
        false ->
            probe_reset(S);
        true ->
            case maps:get(probe_outstanding, S) of
                none -> probe_send(S);
                _ -> probe_missed(S)
            end
    end.

probe_reset(S) -> S#{probe_outstanding => none, probe_misses => 0, probe_cpu => none}.

%% Not sequenced or persisted: a probe means nothing after a reattach.
probe_send(S = #{probe_seq := Seq0}) ->
    Seq = Seq0 + 1,
    write(S, json:encode(#{ping => Seq})),
    S#{probe_seq => Seq, probe_outstanding => Seq}.

%% The kernel answered: it can run Python, whatever its cell is doing.
probe_answered(Seq, S = #{probe_outstanding := Seq}) ->
    case maps:get(unresponsive, S) of
        false -> ok;
        Verdict -> log({kernel_answering_again, maps:get(kernel, S), Verdict, probe_detail(S)})
    end,
    probe_reset(S#{unresponsive => false});
probe_answered(_, S) ->
    S.

probe_missed(S = #{probe_misses := Misses0}) ->
    Misses = Misses0 + 1,
    Now = erlang:monotonic_time(millisecond),
    Sample = sample(S),
    %% CPU time is compared across the window from the first miss.
    First =
        case {maps:get(probe_cpu, S), Sample} of
            {none, {_, Cpu}} when is_integer(Cpu) -> {Now, Cpu};
            {Kept, _} -> Kept
        end,
    S1 = S#{probe_misses => Misses, probe_cpu => First},
    case Misses >= ?PROBE_MISSES of
        true -> judged(classify(maps:get(remote, S1) =/= none, Sample, First, Now), S1);
        false -> S1
    end.

%% Why a kernel is not answering, from what its process is doing. A remote
%% process cannot be looked at from here. Asleep: holding the interpreter
%% without using the CPU (a C call that blocks with the GIL held), so nothing
%% will come out of it. Spinning: native code computing with the GIL held (a
%% C loop, catastrophic regex backtracking, a huge sort), which may finish,
%% so only its deadline ends it.
classify(true, _, _, _) ->
    unresponsive;
classify(_, gone, _, _) ->
    gone;
classify(_, {stopped, _}, _, _) ->
    stopped;
classify(_, {live, Cpu}, {Since, Cpu0}, Now) when is_integer(Cpu), is_integer(Cpu0), Now > Since ->
    case (Cpu - Cpu0) * ?ASLEEP_CPU_DIVISOR < Now - Since of
        true -> asleep;
        false -> spinning
    end;
classify(_, _, _, _) ->
    unresponsive.

%% A verdict informs; a deadline ends. Native code holding the interpreter
%% may still return (a C call that blocks for a while holds the GIL just as
%% one that never returns does), and ending it would lose the namespace, so
%% nothing is ended on the verdict alone: a cell's deadline ends it, here or
%% in the kernel, and a kernel nothing bounds (no cell waited for, none
%% backgrounded here: busy since a daemon restart, or running cells this
%% owner never sent) that is asleep or stopped is given the idle limit, as
%% an orphan is. The verdict is said once in the log, and to a waiting
%% caller whose cell has run past the background threshold, since the
%% kernel's own background reply cannot get out.

%% the relay reports the closed socket in a moment
judged(gone, S) ->
    S;
judged(Verdict, S0) ->
    S =
        case maps:get(unresponsive, S0) of
            false ->
                log({kernel_unresponsive, maps:get(kernel, S0), Verdict, probe_detail(S0)}),
                S0;
            _ ->
                S0
        end,
    S1 = S#{unresponsive => Verdict},
    Idle =
        (Verdict =:= asleep orelse Verdict =:= stopped) andalso unbounded(S1) andalso
            silent_ms(S1) >= albedo_clock:delay(idle_limit_ms()),
    case Idle of
        true -> wedged({idle, Verdict}, S1);
        false -> synthesize_background(Verdict, S1)
    end.

unbounded(S) -> maps:get(active, S) =:= none andalso map_size(maps:get(running, S)) =:= 0.

silent_ms(#{probe_cpu := {Since, _}}) -> erlang:monotonic_time(millisecond) - Since;
silent_ms(_) -> 0.

%% ALBEDO_IDLE_SECONDS as server.gleam reads it: 10 minutes, clamped to a week.
idle_limit_ms() ->
    Seconds =
        case string:to_integer(os:getenv("ALBEDO_IDLE_SECONDS", "")) of
            {Value, []} -> min(max(Value, 1), 604800);
            _ -> 600
        end,
    Seconds * 1000.

synthesize_background(Verdict, S = #{active := {From, Ref, Timer, Caller, Id}, started := Started}) ->
    Now = erlang:monotonic_time(millisecond),
    Threshold = background_threshold(),
    case maps:get(Id, Started, none) of
        {Timeout, At, Summary, Durable} when Now - At >= Threshold ->
            erlang:cancel_timer(Timer),
            demonitor(Caller, [flush]),
            Note = unresponsive_note(Verdict, Id, Timeout, S),
            From ! {Ref, {ok, done_json(Id, <<"backgrounded">>, (Now - At) / 1000, Note)}},
            backgrounded(Id, Timeout, At, Summary, Durable, true, S#{active => none});
        _ ->
            S
    end;
synthesize_background(_, S) ->
    S.

%% The kernel's own threshold (albedo_cells.BACKGROUND_SECONDS), in ms.
background_threshold() ->
    Raw = os:getenv("ALBEDO_CELL_BACKGROUND_SECONDS", ""),
    Seconds =
        case string:to_float(Raw) of
            {F, []} ->
                F;
            _ ->
                case string:to_integer(Raw) of
                    {I, []} -> I;
                    _ -> 60
                end
        end,
    round(max(0.01, Seconds) * 1000).

%% End a kernel past what bounded it: say so to whoever waits, journal the
%% cells backgrounded here and wake the session for them, and end it with
%% its jobs. The owner exits; the session's next open boots a fresh kernel,
%% which restores the namespace last saved to disk.
wedged(Verdict, S = #{kernel := Kernel, port := Port}) ->
    log({kernel_wedged, Kernel, Verdict, probe_detail(S)}),
    Note = wedged_note(Verdict, S),
    S1 = answer_wedged(Note, S),
    journal_wedged(Note, S1),
    %% A shutdown frame cannot be read by it; straight to the signal ladder.
    close_port(Port),
    report(wedged, shutdown(S1#{port => none}, ?ESCALATE_TERM_MS, ?ESCALATE_KILL_MS)),
    wedged.

%% A cell's threads kept the kernel past its memory cap after the cap
%% interrupted it (albedo_cells.stop_threads), and its done frame asks for a
%% new kernel. The kernel and its jobs end first and the caller hears the
%% result after, so the session's next cell finds this owner gone and boots a
%% fresh kernel, which restores the namespace last saved to disk, as after a
%% wedge.
restart(Restart, S = #{kernel := Kernel}) ->
    Done = maps:remove(<<"restart">>, Restart),
    case {Done, maps:get(active, S)} of
        {#{<<"id">> := Id}, {From, Ref, Timer, Caller, Id}} ->
            log({kernel_restart, Kernel, memory_cap}),
            erlang:cancel_timer(Timer),
            demonitor(Caller, [flush]),
            report(restart, shutdown(S#{active => none}, ?TERM_MS, ?KILL_MS)),
            From ! {Ref, {ok, iolist_to_binary(json:encode(Done))}},
            nil;
        _ ->
            loop(notice(S, handle_frame(Done, S)))
    end.

answer_wedged(Note, S = #{active := {From, Ref, Timer, Caller, Id}}) ->
    erlang:cancel_timer(Timer),
    demonitor(Caller, [flush]),
    Ran =
        case maps:get(Id, maps:get(started, S), none) of
            {_, At, _, _} -> (erlang:monotonic_time(millisecond) - At) / 1000;
            none -> 0.0
        end,
    From ! {Ref, {ok, done_json(Id, <<"interrupted">>, Ran, Note)}},
    S#{active => none};
answer_wedged(_, S) ->
    S.

%% Backgrounded cells get their result in the journal and then the wake the
%% kernel would have sent, off this process: the host may answer slowly, and
%% the kernel's end need not wait for it.
journal_wedged(Note, #{running := Running, host := Host}) when map_size(Running) > 0 ->
    Now = erlang:monotonic_time(millisecond),
    Cells = [
        {Id, <<"interrupted">>, (Now - At) / 1000, Summary, Note}
     || Id := #{at := At, summary := Summary} <- Running
    ],
    spawn(fun() ->
        [
            host_call(Host, <<"cells.finish">>, #{
                <<"id">> => Id, <<"outcome">> => done_map(Id, Status, Ran, Note)
            })
         || {Id, Status, Ran, _, _} <- Cells
        ],
        announce(Host, Cells)
    end);
journal_wedged(_, _) ->
    ok.

%% The wake albedo_cells.announce_cells sends, for cells ended here. A busy
%% session is asked again every two seconds, as the kernel asks.
announce(_, []) -> ok;
announce(Host, Cells) -> announce(Host, Cells, 150).

announce(_, _, 0) ->
    ok;
announce(Host, Cells, Tries) ->
    Display = lists:join(<<"\n">>, [
        io_lib:format("cell finished (status=~s, ran ~.1fs): ~s", [Status, Ran, Summary])
     || {_, Status, Ran, Summary, _} <- Cells
    ]),
    Listed = lists:join(<<"; ">>, [
        [
            io_lib:format("~s: status=~s, ran ~.1fs", [Id, Status, Ran]),
            case Why of
                <<>> -> <<>>;
                _ -> [<<" ">>, Why]
            end
        ]
     || {Id, Status, Ran, _, Why} <- Cells
    ]),
    Args = #{
        <<"display">> => iolist_to_binary(Display),
        <<"text">> => iolist_to_binary([
            <<"<system-note>background python cells finished: ">>,
            Listed,
            <<". output.read(id) reads the output and await cells.info(id) reads the status; ",
                "if nothing else is needed, reply briefly and stay idle.</system-note>">>
        ])
    },
    case
        try
            json:decode(host_call(Host, <<"cells.completed">>, Args))
        catch
            _:_ -> #{}
        end
    of
        #{<<"ok">> := false, <<"code">> := <<"busy">>} ->
            timer:sleep(2000),
            announce(Host, Cells, Tries - 1);
        _ ->
            ok
    end.

done_map(Id, Status, Ran, Note) ->
    #{
        <<"type">> => <<"done">>,
        <<"id">> => Id,
        <<"status">> => Status,
        <<"duration">> => Ran,
        <<"output">> => Note,
        <<"value">> => <<>>,
        <<"truncated">> => false,
        <<"images">> => []
    }.

done_json(Id, Status, Ran, Note) -> iolist_to_binary(json:encode(done_map(Id, Status, Ran, Note))).

probe_detail(S = #{probe_misses := Misses, probe_cpu := Cpu}) ->
    Now = erlang:monotonic_time(millisecond),
    #{
        misses => Misses,
        silent_ms =>
            case Cpu of
                {Since, _} -> Now - Since;
                none -> 0
            end,
        cpu_ms =>
            case {Cpu, sample(S)} of
                {{_, Cpu0}, {_, Cpu1}} when is_integer(Cpu1) -> Cpu1 - Cpu0;
                _ -> unknown
            end,
        cells => maps:get(cells, S, 0),
        running => maps:keys(maps:get(running, S))
    }.

silent_seconds(S) ->
    #{silent_ms := Ms} = probe_detail(S),
    integer_to_binary(max(1, Ms div 1000)).

replaced() ->
    <<" albedo ended the kernel and its jobs. the next cell starts a fresh kernel and restores the variables last saved to disk; check side effects before rerunning anything.]">>.

wedged_note({idle, Verdict}, S) ->
    <<"[the python kernel had not answered for ", (silent_seconds(S))/binary,
        " s with nothing bounding it: ", (holding(Verdict))/binary, ".", (replaced())/binary>>;
wedged_note({deadline, Id}, S) ->
    Timeout =
        case {maps:get(running, S), maps:get(started, S)} of
            {#{Id := #{timeout := Ms}}, _} -> integer_to_binary(Ms div 1000);
            {_, #{Id := {Ms, _, _, _}}} -> integer_to_binary(Ms div 1000);
            _ -> <<"its">>
        end,
    Why =
        case maps:get(unresponsive, S) of
            false -> <<"an interrupt caught and ignored">>;
            Verdict -> holding(Verdict)
        end,
    <<"[cell ", Id/binary, " ran past its deadline of ", Timeout/binary,
        " s and did not stop when interrupted (", Why/binary, ").", (replaced())/binary>>.

holding(asleep) ->
    <<"native code was holding the interpreter while blocked, using no CPU (a C call waiting with the GIL held)">>;
holding(stopped) ->
    <<"the process was stopped (SIGSTOP, or a zombie)">>;
holding(spinning) ->
    <<"native code was holding the interpreter at full CPU (a C extension loop, catastrophic regex backtracking, a huge sort)">>;
holding(_) ->
    <<"native code was holding the interpreter">>.

unresponsive_note(Verdict, Id, Timeout, S) ->
    Doing =
        case Verdict of
            asleep ->
                <<"using no CPU: native code is holding the interpreter while blocked (a C call waiting with the GIL held)">>;
            _ ->
                <<"native code is holding the interpreter (a C extension loop, catastrophic regex backtracking, a huge sort)">>
        end,
    <<"[cell ", Id/binary, " is still running, but the kernel has not answered for ",
        (silent_seconds(S))/binary, " s, ", Doing/binary,
        ", so it cannot report output, be interrupted, or "
        "send its own background notice. it ends at its deadline (",
        (integer_to_binary(Timeout div 1000))/binary,
        " s), when albedo ends and replaces the kernel if it still has not answered; the user can "
        "/kernel restart it sooner. give the user a short status report and end your turn; the session "
        "wakes when the cell ends.]">>.

%% {live | stopped, CpuMs | unknown} for a local kernel's process, `gone`, or
%% `unknown`. From /proc on Linux, ps elsewhere.
sample(#{remote := none, target := #{pid := Pid}}) when is_integer(Pid), Pid > 1 ->
    case file:read_file("/proc/" ++ integer_to_list(Pid) ++ "/stat") of
        {ok, Stat} ->
            stat_sample(Stat);
        {error, enoent} ->
            case filelib:is_dir("/proc/self") of
                true -> gone;
                false -> ps_sample(Pid)
            end;
        {error, _} ->
            unknown
    end;
sample(_) ->
    unknown.

%% After the command name: the state, then utime and stime (fields 14 and 15
%% of the line) in clock ticks, 100 a second on every Linux that matters.
stat_sample(Stat) ->
    [_, After] = string:split(Stat, <<")">>, trailing),
    case binary:split(string:trim(After, leading), <<" ">>, [global, trim_all]) of
        [<<State, _/binary>> | Rest] when length(Rest) >= 12 ->
            case {string:to_integer(lists:nth(11, Rest)), string:to_integer(lists:nth(12, Rest))} of
                {{User, <<>>}, {System, <<>>}} -> {stated(State), (User + System) * 10};
                _ -> {stated(State), unknown}
            end;
        _ ->
            unknown
    end.

ps_sample(Pid) ->
    case ps(["-o", "state=,time=", "-p", integer_to_list(Pid)]) of
        {ok, Output} ->
            case binary:split(string:trim(Output), <<" ">>, [global, trim_all]) of
                [<<State, _/binary>>, Time | _] -> {stated(State), cpu_ms(Time)};
                _ -> unknown
            end;
        Other ->
            Other
    end.

stated(State) when State =:= $T; State =:= $t; State =:= $Z -> stopped;
stated(_) -> live.

%% ps's cumulative CPU time, [[hours:]minutes:]seconds[.hundredths], in ms.
cpu_ms(Time) ->
    try
        Seconds = lists:foldl(
            fun(Part, Acc) ->
                Acc * 60 +
                    case string:to_float(Part) of
                        {F, <<>>} ->
                            F;
                        _ ->
                            case string:to_integer(Part) of
                                {I, <<>>} -> I;
                                _ -> throw(invalid)
                            end
                    end
            end,
            0,
            binary:split(Time, <<":">>, [global])
        ),
        round(Seconds * 1000)
    catch
        throw:invalid -> unknown
    end.

remove_stop_caller(Caller, S) ->
    Stopping = maps:get(stopping, S, #{}),
    Found = maps:fold(
        fun(Id, Waiters, Acc) ->
            case lists:partition(fun({_, _, _, C}) -> C =:= Caller end, Waiters) of
                {[], _} -> Acc;
                {Removed, Keep} -> [{Id, Removed, Keep} | Acc]
            end
        end,
        [],
        Stopping
    ),
    case Found of
        [] ->
            not_found;
        Matches ->
            NewStopping = lists:foldl(
                fun({Id, Removed, Keep}, Acc) ->
                    lists:foreach(fun({_, _, Timer, _}) -> erlang:cancel_timer(Timer) end, Removed),
                    case Keep of
                        [] -> maps:remove(Id, Acc);
                        _ -> Acc#{Id => Keep}
                    end
                end,
                Stopping,
                Matches
            ),
            {found, S#{stopping => NewStopping}}
    end.

%% The Gleam link: the durable outbox and host-call ledger. A storage failure
%% is logged and never stops the kernel; the frame still goes out. Once the
%% store is gone (its owner died) there is nothing left to record.
link_persist(S = #{link := {link, Persist, _, _, _, _, _, _, _, _, _}}, Seq, Frame, Cell) ->
    guarded(S, fun() -> Persist(Seq, Frame, undropped(S), Cell) end).
link_ack(S = #{link := {link, _, Ack, _, _, _, _, _, _, _, _}}, Upto) ->
    guarded(S, fun() -> Ack(Upto) end).
link_pending(S = #{link := {link, _, _, Pending, _, _, _, _, _, _, _}}) ->
    case guarded(S, Pending) of
        Frames when is_list(Frames) -> Frames;
        _ -> []
    end.
link_call(S = #{link := {link, _, _, _, Call, _, _, _, _, _, _}}, Id) ->
    case guarded(S, fun() -> Call(Id) end) of
        State when State =:= fresh; State =:= answered; State =:= unknown -> State;
        _ -> fresh
    end.
link_reply(S = #{link := {link, _, _, _, _, Reply, _, _, _, _, _}}, Id, Seq, Frame) ->
    guarded(S, fun() -> Reply(Id, Seq, Frame, undropped(S)) end).
%% The acknowledgment the outbox has not applied yet, or 0.
undropped(#{kack := Ack, kdropped := Dropped}) when Ack > Dropped -> Ack;
undropped(_) -> 0.
link_record(S = #{link := {link, _, _, _, _, _, Record, _, _, _, _}}, Fields) ->
    guarded(S, fun() -> Record(maps:filter(fun(_, V) -> V =/= nil end, Fields)) end).
link_forget(S = #{link := {link, _, _, _, _, _, _, Forget, _, _, _}}) -> guarded(S, Forget).
link_own(S = #{link := {link, _, _, _, _, _, _, _, Own, _, _}}, Groups) ->
    guarded(S, fun() -> Own(iolist_to_binary(Groups)) end).
link_orphan(S = #{link := {link, _, _, _, _, _, _, _, _, Orphan, _}}) -> guarded(S, Orphan).
link_lose(S = #{link := {link, _, _, _, _, _, _, _, _, _, Lose}}, Reason) ->
    guarded(S, fun() -> Lose(Reason) end).

guarded(#{owner := Owner}, Fun) ->
    case is_process_alive(Owner) of
        false ->
            error;
        true ->
            try
                Fun()
            catch
                Class:Reason ->
                    log({kernel_link, Class, Reason}),
                    error
            end
    end.

%% Ask the kernel to clean up, wait, then end whatever it left behind. The job
%% groups live in their own sessions, so the kernel's death never reaps them.
shutdown(S, TermMs, KillMs) ->
    {Result, _, _} = shutdown_state(S, TermMs, KillMs),
    Result.

shutdown_state(S = #{target := Target}, TermMs, KillMs) ->
    S1 =
        case S of
            #{port := none} -> S;
            _ -> send(#{type => <<"shutdown">>}, S)
        end,
    Jobs = maps:get(groups, S1),
    {Settled, ShutdownJobs} =
        case maps:get(exited, S1, false) orelse maps:get(port, S1) =:= none of
            true -> {S1, Jobs};
            false -> await_exit(S1, erlang:monotonic_time(millisecond) + ?SHUTDOWN_GRACE, Jobs)
        end,
    %% The leader exiting does not prove its group empty: plain subprocesses
    %% from a cell inherit the kernel group and can outlive it.
    Kernel =
        case Target of
            none -> [];
            _ -> [target_spec(<<"kernel">>, Target)]
        end,
    Targets = Kernel ++ job_specs(maps:get(groups, Settled)),
    Supervised = supervise(Settled, Targets, TermMs, KillMs),
    Result = reap_finish(record_lost(Settled, Supervised), verdict(Supervised)),
    {Result, Settled#{port => none}, ShutdownJobs}.

abandon(S) -> report(owner_lost, shutdown(S, ?TERM_MS, ?KILL_MS)).

%% Keep accepting ownership transfers while shutdown is in flight. A job may
%% finish spawning after the shutdown request was sent.
await_exit(S = #{port := Port}, Deadline, Jobs) ->
    Known = maps:merge(Jobs, maps:get(groups, S)),
    Now = erlang:monotonic_time(millisecond),
    case Now >= Deadline of
        true ->
            {S, Known};
        false ->
            receive
                {Port, {exit_status, _}} ->
                    {S#{port => none}, Known};
                {Port, {data, Data}} ->
                    case wire(Data, S) of
                        {frame, Frame, S1} -> await_exit(track(Frame, S1), Deadline, Known);
                        {_, _, S1} -> await_exit(S1, Deadline, Known);
                        {skip, S1} -> await_exit(S1, Deadline, Known);
                        invalid -> await_exit(S, Deadline, Known)
                    end
            after min(50, Deadline - Now) -> await_exit(S, Deadline, Known)
            end
    end.

track(#{<<"type">> := <<"job_start">>, <<"id">> := Id, <<"pgid">> := Pgid} = Message, S) when
    is_integer(Pgid), Pgid > 1
->
    start_job(Message, Id, S);
track(#{<<"type">> := <<"job">>, <<"id">> := Id} = Message, S) ->
    %% A job keeps its entry while its group survives, so cleanup failures stay owned.
    case maps:get(<<"cleanup">>, Message, none) of
        #{<<"gone">> := true} ->
            gone(Id, S);
        %% unverified: keep owning the group
        none ->
            S;
        Cleanup ->
            log({job_cleanup_failed, Id, Cleanup}),
            S
    end;
track(#{<<"type">> := <<"cleanup">>, <<"failures">> := Failures}, S) ->
    log({kernel_cleanup_failed, Failures}),
    S;
track(_, S) ->
    S.

%% One checked helper process ends every target and returns its verdicts. It
%% runs where the targets live: the pids of a remote kernel and its jobs are
%% that host's, so their ladder runs there over ssh and never here. When ssh
%% cannot reach the host the targets are left to the kernel's own grace exit,
%% and the error says so.
supervise(_, [], _, _) ->
    {ok, []};
supervise(S, Targets, TermMs, KillMs) ->
    Request = iolist_to_binary(
        json:encode(#{targets => Targets, term_ms => TermMs, kill_ms => KillMs})
    ),
    case S of
        #{remote := {some, {remote, {commands, _, _, Signal, _, _, _, _}, Host}}} ->
            {Ssh, Argv, _, Env} = ssh_command(S, Signal),
            case run_helper(Ssh, Argv, Env, ?REMOTE_HELPER_WAIT, [Request, $\n]) of
                {error, Reason} ->
                    {error,
                        iolist_to_binary([
                            <<"ending the kernel on ">>,
                            Host,
                            <<" over ssh failed, so its own grace exit is left to end it: ">>,
                            Reason
                        ])};
                Verdict ->
                    Verdict
            end;
        _ ->
            case local_paths() of
                {ok, {Python, Script}} ->
                    case albedo_signals:request(Request, ?HELPER_WAIT) of
                        unavailable ->
                            Helper = filename:join(
                                filename:dirname(Script), <<"albedo_signal.py">>
                            ),
                            run_helper(
                                albedo_process_name:python(Python, "signal"),
                                [<<"-u">>, Helper, Request],
                                clean_environment(),
                                ?HELPER_WAIT,
                                []
                            );
                        {error, _} = Failed ->
                            Failed;
                        Answer ->
                            decode_answer(Answer)
                    end;
                {error, Reason} ->
                    {error, detail(Reason)}
            end
    end.

discover(Home, Known) ->
    Runs = filename:join(Home, <<"run">>),
    case file:list_dir(Runs) of
        {error, enoent} ->
            {ok, []};
        {ok, Entries} ->
            Recorded = maps:from_keys(Known, true),
            AllKnown = lists:all(
                fun(Entry) ->
                    maps:is_key(filename:join(Runs, Entry), Recorded)
                end,
                Entries
            ),
            case AllKnown of
                true -> {ok, []};
                false -> discover_unknown(Home, Known)
            end;
        _ ->
            discover_unknown(Home, Known)
    end.

%% Keep identity and process-group validation in the Python owner.
discover_unknown(Home, Known) ->
    case local_paths() of
        {ok, {Python, Script}} ->
            Helper = filename:join(filename:dirname(Script), <<"albedo_signal.py">>),
            Request = json:encode(#{discover => Home, known => Known}),
            run_helper(
                albedo_process_name:python(Python, "signal"),
                [<<"-u">>, Helper, <<"-">>],
                clean_environment(),
                ?HELPER_WAIT,
                [Request, $\n]
            );
        {error, Reason} ->
            {error, detail(Reason)}
    end.

%% Input, when there is any, is the helper's one line of stdin.
run_helper(Exe, Args, Env, Wait, Input) ->
    try
        open_port(
            {spawn_executable, binary_to_list(Exe)},
            [
                binary,
                exit_status,
                use_stdio,
                {args, [binary_to_list(A) || A <- Args]},
                {env, Env}
            ]
        )
    of
        Port ->
            _ = Input =:= [] orelse send_port(Port, Input),
            collect(Port, <<>>, erlang:monotonic_time(millisecond) + Wait)
    catch
        _:Reason -> {error, detail(Reason)}
    end.

%% ssh to a remote kernel's host, running one of the commands albedo_ssh.py
%% built for it: the executable, its arguments, the local directory and the
%% environment. Nothing is quoted here.
ssh_command(
    #{remote := {some, {remote, {commands, [Ssh | Options], _, _, _, _, _, AuthSock}, _}}}, Command
) ->
    Exe =
        case os:find_executable(binary_to_list(Ssh)) of
            false -> Ssh;
            Found -> unicode:characters_to_binary(Found)
        end,
    Env =
        case AuthSock of
            {some, Sock} -> [{"SSH_AUTH_SOCK", binary_to_list(Sock)} | clean_environment()];
            none -> clean_environment()
        end,
    {Exe, Options ++ [Command], <<"/">>, Env}.

%% A remote kernel's run directory goes with a short ssh command; the kernel
%% exits within a second of it disappearing, as a local one does.
remove_run_dir(
    S = #{remote := {some, {remote, {commands, _, _, _, Remove, _, _, _}, _}}, run_dir := RunDir}
) ->
    {Ssh, Argv, _, Env} = ssh_command(S, Remove),
    _ = run_helper(Ssh, Argv, Env, ?REMOTE_HELPER_WAIT, [RunDir, $\n]),
    ok;
remove_run_dir(#{run_dir := RunDir}) ->
    _ = file:del_dir_r(RunDir),
    ok.

%% The helper has its own OS alarm (< HELPER_WAIT). Drain to exit_status even
%% on output overflow; closing a port alone is not proof its child exited.
collect(Port, Buffer, Deadline) ->
    Now = erlang:monotonic_time(millisecond),
    if
        Now >= Deadline ->
            close_port(Port),
            {error, <<"termination helper timed out">>};
        true ->
            receive
                {Port, {data, Data}} when
                    is_binary(Buffer), byte_size(Buffer) + byte_size(Data) =< ?HELPER_OUTPUT
                ->
                    collect(Port, <<Buffer/binary, Data/binary>>, Deadline);
                {Port, {data, _}} ->
                    collect(Port, overflow, Deadline);
                {Port, {exit_status, 0}} when is_binary(Buffer) -> decode_verdict(Buffer);
                {Port, {exit_status, 0}} ->
                    {error, <<"termination helper output exceeded">>};
                {Port, {exit_status, Status}} ->
                    {error, detail({helper_exit, Status, Buffer})};
                {'EXIT', Port, _} ->
                    {error, <<"termination helper port exited">>}
            after 50 -> collect(Port, Buffer, Deadline)
            end
    end.

decode_verdict(Buffer) ->
    try json:decode(Buffer) of
        Answer -> decode_answer(Answer)
    catch
        _:Reason -> {error, detail({bad_verdict, Reason, Buffer})}
    end.

decode_answer(#{<<"ok">> := true, <<"kernels">> := Kernels}) when is_list(Kernels) -> {ok, Kernels};
decode_answer(#{<<"ok">> := true, <<"targets">> := Targets}) when is_list(Targets) -> {ok, Targets};
decode_answer(#{<<"ok">> := false, <<"error">> := Error}) -> {error, Error};
decode_answer(_) -> {error, <<"termination helper returned no verdict">>}.

verdict({ok, Verdicts}) ->
    verdict(Verdicts);
verdict({error, Reason}) when is_binary(Reason) -> {error, Reason};
verdict({error, Reason}) ->
    {error, detail(Reason)};
verdict(Verdicts) when is_list(Verdicts) ->
    case [V || V <- Verdicts, maps:get(<<"gone">>, V, false) =:= false] of
        [] -> ok;
        Survived -> {error, iolist_to_binary(lists:join("; ", [describe(V) || V <- Survived]))}
    end.

describe(V) ->
    io_lib:format(
        "~ts: process group ~p survived ~ts~ts~ts",
        [
            maps:get(<<"label">>, V, <<"target">>),
            maps:get(<<"pgid">>, V, nil),
            lists:join("+", maps:get(<<"signals">>, V, [])),
            detail_text(maps:get(<<"failures">>, V, [])),
            detail_text(maps:get(<<"note">>, V, <<>>))
        ]
    ).

detail_text([]) -> "";
detail_text(<<>>) -> "";
detail_text(Detail) when is_list(Detail) -> io_lib:format(" (~ts)", [lists:join("; ", Detail)]);
detail_text(Detail) -> io_lib:format(" (~ts)", [Detail]).

%% Identity the kernel declared for itself; a port's os_pid is trustworthy only
%% while that port is alive.
target_of(M) -> proc_spec(maps:get(<<"pid">>, M, nil), M).
group_of(M) ->
    Pid =
        case maps:get(<<"pid">>, M, nil) of
            nil -> maps:get(<<"pgid">>, M, nil);
            P -> P
        end,
    proc_spec(Pid, M).
proc_spec(Pid, M) ->
    #{
        pid => Pid,
        pgid => maps:get(<<"pgid">>, M, nil),
        leader => maps:get(<<"leader">>, M, nil),
        command => maps:get(<<"command">>, M, <<>>),
        service => maps:get(<<"service">>, M, false) =:= true,
        cell => maps:get(<<"cell">>, M, nil)
    }.

target_spec(Label, #{pid := Pid, pgid := Pgid, leader := Leader}) ->
    Base = #{label => iolist_to_binary(Label), pid => Pid, pgid => Pgid},
    %% json:encode(nil) is the string "nil", which the helper would mistake for
    %% a process identity and reject even while an untagged group is alive.
    case Leader of
        nil -> Base;
        _ -> Base#{leader => Leader}
    end.

job_specs(Groups) ->
    [target_spec(<<"job ", Id/binary>>, Spec) || Id := Spec <- Groups].

%% A boot that failed before the kernel declared itself ends the bridge and
%% removes the run directory, which a kernel that did start notices and
%% leaves; one that did declare itself is supervised like any shutdown.
reap_start(S = #{port := Port}) ->
    Bridge =
        case is_port(Port) andalso erlang:port_info(Port, os_pid) of
            {os_pid, OsPid} when is_integer(OsPid), OsPid > 1 ->
                [#{label => <<"bridge">>, pid => OsPid}];
            _ ->
                []
        end,
    Kernel =
        case maps:get(target, S) of
            none -> [];
            Target -> [target_spec(<<"kernel">>, Target)]
        end,
    %% The bridge is always this machine's process, even when it is an ssh
    %% client and the kernel runs elsewhere.
    Local = verdict(supervise(S#{remote => none}, Bridge, ?TERM_MS, ?KILL_MS)),
    Supervised = supervise(S, Kernel ++ job_specs(maps:get(groups, S)), ?TERM_MS, ?KILL_MS),
    Owned = verdict(Supervised),
    Result =
        case Local of
            ok -> Owned;
            _ -> Local
        end,
    report(startup_reaped, reap_finish(record_lost(S, Supervised), Result)).

record_lost(S = #{lost := true, groups := Groups}, {ok, Verdicts}) ->
    Signaled =
        #{
            Id => maps:get(Id, Groups)
         || #{<<"label">> := <<"job ", Id/binary>>, <<"signals">> := [_ | _]} <- Verdicts,
            is_map_key(Id, Groups)
        },
    S1 = owns(S, Signaled),
    link_lose(S1, death_note(S1)),
    S1;
record_lost(S = #{lost := true}, _) ->
    link_lose(S, death_note(S)),
    S;
record_lost(S, _) ->
    S.

%% The kernel is gone for good: its durable link and run directory go too.
reap_finish(S = #{port := Port}, Result) ->
    close_port(Port),
    case Result of
        ok ->
            case link_forget(S) of
                {ok, nil} ->
                    remove_run_dir(S),
                    ok;
                {error, Reason} ->
                    {error, <<"kernel ownership cleanup failed: ", Reason/binary>>};
                _ ->
                    {error, <<"kernel ownership cleanup was not confirmed">>}
            end;
        _ ->
            Result
    end.

close_port(none) ->
    ok;
close_port(Relay) when is_pid(Relay) ->
    Relay ! {self(), close},
    ok;
close_port(Port) ->
    _ =
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
    ok.

send_port(Relay, Data) when is_pid(Relay) ->
    Relay ! {self(), {command, Data}},
    ok;
send_port(Port, Data) ->
    _ =
        try
            port_command(Port, Data)
        catch
            _:_ -> ok
        end,
    ok.

%% A failure with no caller to answer goes to the log; a clean outcome is silent.
report(_Event, ok) -> ok;
report(Event, {ok, Verdicts}) -> report(Event, verdict(Verdicts));
report(Event, {error, Reason}) -> log({Event, Reason});
report(Event, Outcome) -> log({Event, Outcome}).

%% Pinned to this node's user (the daemon log): a process started for a remote
%% caller, such as an inspection probe, has that node's group leader, and
%% logger would print the event there instead.
log(Event) ->
    _ =
        try
            logger:error("albedo_python: ~0p", [Event], #{gl => whereis(user)})
        catch
            _:_ -> ok
        end,
    ok.

detail(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).

local_paths() ->
    case os:find_executable("python3") of
        false ->
            {error, {unavailable, <<"python3 not found on PATH">>}};
        Python ->
            {ok, {
                unicode:characters_to_binary(Python),
                unicode:characters_to_binary(
                    filename:absname(
                        filename:join([albedo_code:priv_dir(), "python", "albedo_kernel.py"])
                    )
                )
            }}
    end.

%% Python and the bridge beside the packaged kernel script.
paths() ->
    case local_paths() of
        {ok, {Python, Script}} ->
            {ok, {Python, filename:join(filename:dirname(Script), <<"albedo_bridge.py">>)}};
        Error ->
            Error
    end.

%% New kernels start from the daemon's own tree, which in a checkout is the
%% working tree: a half-saved edit there reaches every fresh boot. Each tree a
%% fresh local kernel starts cleanly from is copied under the home by its
%% bundle digest, and `good` names the newest; a fresh boot that fails can try
%% that copy instead (kernel.gleam), so a broken tree never leaves a session
%% without a kernel. None when there is no copy, or it is the tree as it reads now.
fallback_paths() ->
    case {local_paths(), file:read_file(filename:join(good_root(), <<"good">>))} of
        {{ok, {Python, Script}}, {ok, Named}} ->
            Digest = string:trim(Named),
            Bridge = filename:join([good_root(), Digest, <<"albedo_bridge.py">>]),
            case
                filelib:is_regular(Bridge) andalso
                    bundle_digest(filename:dirname(Script)) =/= Digest
            of
                true -> {ok, {Python, Bridge}};
                false -> {error, nil}
            end;
        _ ->
            {error, nil}
    end.

good_root() ->
    filename:absname(filename:join(albedo_extension_settings:home(), <<"kernel-bundles">>)).

%% Whether a bridge path is in the daemon's own tree, not a saved copy.
primary(Bridge) ->
    case local_paths() of
        {ok, {_, Script}} -> filename:dirname(Script) =:= filename:dirname(Bridge);
        _ -> true
    end.

%% A fresh local kernel from the daemon's own tree reached ready on the bundle
%% its port owner hashed: that tree boots, so it is saved, off the boot path.
keep_good(#{remote := none, bridge := Bridge, bundle := Bundle, kernel_bundle := Bundle}) when
    is_binary(Bundle)
->
    case primary(Bridge) of
        true ->
            spawn(fun() -> save_good(filename:dirname(Bridge), Bundle) end),
            ok;
        false ->
            ok
    end;
keep_good(_) ->
    ok.

save_good(Dir, Digest) ->
    Root = good_root(),
    Target = filename:join(Root, Digest),
    try
        case filelib:is_dir(Target) of
            true ->
                _ = file:change_time(Target, calendar:local_time());
            false ->
                Unique = integer_to_binary(erlang:unique_integer([positive])),
                Copy = filename:join(Root, <<".copy-", Unique/binary>>),
                ok = filelib:ensure_dir(filename:join(Copy, <<"x">>)),
                copy_tree(Dir, Copy),
                %% An edit while copying makes another tree than the one that booted.
                case bundle_digest(Copy) of
                    Digest ->
                        case file:rename(Copy, Target) of
                            ok -> ok;
                            %% another boot saved it first
                            {error, _} -> file:del_dir_r(Copy)
                        end;
                    _ ->
                        file:del_dir_r(Copy),
                        throw(changed)
                end
        end,
        Next = filename:join(
            Root, <<".good-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>
        ),
        ok = file:write_file(Next, Digest),
        ok = file:rename(Next, filename:join(Root, <<"good">>)),
        prune_good(Root, Digest)
    catch
        throw:changed -> ok;
        Class:Reason -> log({kernel_tree_save_failed, Class, Reason})
    end.

copy_tree(From, To) ->
    {ok, Names} = file:list_dir(From),
    lists:foreach(
        fun(Name) ->
            Source = filename:join(From, Name),
            case Name of
                "__pycache__" ->
                    ok;
                ".ruff_cache" ->
                    ok;
                _ ->
                    case filelib:is_dir(Source) of
                        true ->
                            ok = file:make_dir(filename:join(To, Name)),
                            copy_tree(Source, filename:join(To, Name));
                        false ->
                            case file:copy(Source, filename:join(To, Name)) of
                                {ok, _} -> ok;
                                {error, Reason} -> error({copy, Source, Reason})
                            end
                    end
            end
        end,
        Names
    ).

%% Saved trees beyond the newest few go; a kernel still running from one keeps
%% the modules it imported.
prune_good(Root, Keep) ->
    {ok, Names} = file:list_dir(Root),
    Trees = [
        unicode:characters_to_binary(N)
     || N <- Names, length(N) =:= 64, filelib:is_dir(filename:join(Root, N))
    ],
    Dated = lists:reverse(
        lists:sort([{filelib:last_modified(filename:join(Root, T)), T} || T <- Trees, T =/= Keep])
    ),
    Old =
        case length(Dated) > ?GOOD_KEPT of
            true -> lists:nthtail(?GOOD_KEPT, Dated);
            false -> []
        end,
    _ = [file:del_dir_r(filename:join(Root, T)) || {_, T} <- Old],
    ok.

-define(GRACE_SECONDS, 3600).

grace() ->
    case string:to_integer(os:getenv("ALBEDO_KERNEL_GRACE_SECONDS", "")) of
        {Seconds, []} when Seconds >= 0 -> Seconds;
        _ -> ?GRACE_SECONDS
    end.

%% Model tools must not inherit provider credentials or the daemon's client token,
%% and their OpenSSL trusts the roots the daemon does.
clean_environment() ->
    %% Strip daemon internal tokens (e.g. ALBEDO_TOKEN, ALBEDO_API_KEY) and
    %% provider keys, keeping the user's shell/tool environment intact.
    SafeAlbedo = [
        "ALBEDO_HOME",
        "ALBEDO_SSH",
        "ALBEDO_CELL_BACKGROUND_SECONDS",
        "ALBEDO_KERNEL_MEMORY_BYTES"
    ],
    SecretSuffixes = ["_API_KEY", "_TOKEN"],
    IsBlocked = fun(Name) ->
        case lists:prefix("ALBEDO_", Name) of
            true -> not lists:member(Name, SafeAlbedo);
            false -> lists:any(fun(Suffix) -> lists:suffix(Suffix, Name) end, SecretSuffixes)
        end
    end,
    albedo_trust:environment() ++
        [
            {Name, false}
         || Entry <- os:getenv(), Name <- [hd(string:split(Entry, "="))], IsBlocked(Name)
        ].

parse_background_cells(Items) when is_list(Items) ->
    [
        #{
            id => Id,
            command => Command,
            started_at => remote_started(maps:get(<<"started_at">>, Item, 0))
        }
     || Item = #{<<"id">> := Id, <<"command">> := Command} <- Items,
        is_binary(Id),
        is_binary(Command)
    ];
parse_background_cells(_) ->
    [].

background_cells(S) ->
    FromKernel = maps:get(background_cells, S, []),
    Seen = sets:from_list([Id || #{id := Id} <- FromKernel]),
    FromOwner = [
        #{
            id => Id,
            command => maps:get(title, Cell, maps:get(summary, Cell, <<>>)),
            started_at => maps:get(started_at, Cell, 0)
        }
     || Id := Cell <- maps:get(running, S, #{}),
        not sets:is_element(Id, Seen)
    ],
    lists:sort(fun(#{id := A}, #{id := B}) -> A =< B end, FromKernel) ++ FromOwner.

is_parented(Cell, BgIds) when is_binary(Cell) -> sets:is_element(Cell, BgIds);
is_parented(_, _) -> false.

parent_of(Cell, BgIds) when is_binary(Cell) ->
    case sets:is_element(Cell, BgIds) of
        true -> {some, Cell};
        false -> none
    end;
parent_of(_, _) ->
    none.

%% backgrounded cells first, then local job groups and remote jobs by id.
job_summaries(BgCells, BgIds, Groups, Remote) ->
    Cells = [
        {job, Id, none, 'albedo@text_scalars':take(Command, 4096), false, <<"cell">>, none,
            StartedAt}
     || #{id := Id, command := Command, started_at := StartedAt} <- BgCells
    ],
    Local = [{Id, group_summary(Group)} || {Id, Group} <- maps:to_list(Groups)],
    All = lists:sort(Local ++ [{Id, Job} || Job = #{id := Id} <- Remote]),
    Jobs = [
        {job, Id, maps:get(pid, Job, none),
            'albedo@text_scalars':take(maps:get(command, Job, <<>>), 4096),
            maps:get(service, Job, false), <<"command">>,
            parent_of(maps:get(cell, Job, nil), BgIds),
            maps:get(started, Job, 0)}
     || {Id, Job} <- All
    ],
    lists:sublist(Cells ++ Jobs, 100).

group_summary(Group) ->
    Pid =
        case maps:get(pid, Group, nil) of
            P when is_integer(P), P > 0 -> {some, P};
            _ -> none
        end,
    Group#{pid => Pid}.

%% The remote jobs a "jobs" frame or a hello lists. Each runs over ssh, so it
%% owns no group on this machine and has no pid here.
remote_jobs(Items) when is_list(Items) ->
    [
        #{
            id => Id,
            pid => none,
            command => Command,
            service => maps:get(<<"service">>, Item, false) =:= true,
            cell => maps:get(<<"cell">>, Item, nil),
            started => remote_started(maps:get(<<"started">>, Item, 0))
        }
     || Item = #{<<"id">> := Id, <<"command">> := Command} <- Items,
        is_binary(Id),
        is_binary(Command)
    ];
remote_jobs(_) ->
    [].

remote_started(Started) when is_integer(Started), Started >= 0 -> Started;
remote_started(_) -> 0.
