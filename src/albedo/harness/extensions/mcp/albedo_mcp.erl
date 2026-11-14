-module(albedo_mcp).
-export([check_candidate/3]).

-export([prepare_overlay/6, probe_overlay/2]).

-export([
    prepare/7,
    definitions/1,
    context/1,
    offline/1,
    sign_in/1,
    observe/3,
    observer/1,
    closer/1,
    call/3,
    close/1,
    adopt/1
]).

-export([
    preparation_connect/4,
    preparation_save/5,
    preparation_join/5,
    preparation_configured_join/4,
    close_joined/1
]).
-define(PREPARATION, 'albedo@harness@extensions@mcp@preparation').

-define(CATALOGUE, 'albedo@harness@extensions@mcp@catalogue').
-define(DISPATCH, 'albedo@harness@extensions@mcp@dispatch').

-define(CONNECTOR, 'albedo@harness@extensions@mcp@connector').

-define(CLIENT, 'albedo@harness@extensions@mcp@client').
-define(SERVERS, 'albedo@harness@extensions@mcp@servers').

-define(CLOSE_MS, 2500).
-define(WATCHER, 'albedo@harness@extensions@mcp@watcher').

%% `Lookup(Name, Fingerprint)` answers a server's last saved catalogue and
%% `Save(Name, Fingerprint, Catalogue)` replaces it. A server with a saved
%% catalogue is advertised from it at once and dials in the background; one
%% without connects here, since nothing else can say what it offers.
prepare(ConfigJson, Ledger, Session, Lookup, Save, Preparer, Runtime) ->
    try
        {ok, {Candidates, Retry}} = ?SERVERS:configured_candidates(ConfigJson),
        Selection =
            case Candidates of
                [] -> none;
                _ -> {some, {Ledger, Session}}
            end,
        case 'albedo@harness@capabilities':load('albedo@harness@sdk@settings':home(), Selection) of
            {ok, Preferences} ->
                open_servers(Candidates, Preferences, Retry, {Lookup, Save}, {Preparer, Runtime});
            Error ->
                Error
        end
    catch
        _:_ -> {error, <<"MCP configuration is invalid">>}
    end.

%% An editor's servers for one session (see robot-docs/acp.md). Every one
%% must start and answer discovery, or none is kept: unlike configured
%% servers, a partial overlay is a failure. `env` values are literal and stay
%% in memory, passed through the same secrets map creds.json fills. The
%% `mcp` binding reaches them through the editor-mcp extension's routes.
prepare_overlay(ServersJson, Workspace, Lookup, Save, Preparer, Runtime) ->
    try
        {ok, Candidates} = ?SERVERS:overlay_candidates(ServersJson, Workspace),
        case join_overlay(Candidates, [], {Lookup, Save}, {Preparer, Runtime}) of
            {ok, Joined} ->
                finish(
                    Joined,
                    [],
                    ?SERVERS:default_retry(),
                    <<"The editor's MCP servers">>,
                    {Preparer, Runtime}
                );
            Error ->
                Error
        end
    catch
        _:_ -> {error, <<"editor MCP servers are invalid">>}
    end.

%% Probe with no saved catalogue or global writes. A rejected candidate owns
%% no cache entries, and every connection closes before returning its values.
probe_overlay(ServersJson, Workspace) ->
    try
        {ok, Candidates} = ?SERVERS:overlay_candidates(ServersJson, Workspace),
        Cache = {fun(_, _) -> none end, fun(_, _, _) -> nil end},
        case join_overlay(Candidates, [], Cache, self()) of
            {ok, Joined} ->
                try
                    {ok, [
                        {Name, ?SERVERS:fingerprint(Config, Secrets), ?CATALOGUE:encode(Catalogue)}
                     || {Name, Config, Secrets, Catalogue, _} <- Joined
                    ]}
                after
                    close_joined(Joined)
                end;
            Error ->
                Error
        end
    catch
        _:_ -> {error, <<"editor MCP servers are invalid">>}
    end.

join_overlay(Candidates, Joined, Cache, Owners) ->
    ?PREPARATION:overlay(Candidates, Joined, Cache, Owners, fun preparation_join/5).

open_servers(Candidates, Preferences, Retry, Cache, Owners) ->
    case ?PREPARATION:configured(Candidates, Preferences, Cache, Owners) of
        {ok, {Joined, Offline}} ->
            finish(
                Joined,
                Offline,
                Retry,
                <<"Configured MCP servers">>,
                Owners
            );
        Error ->
            Error
    end.

preparation_configured_join(Name, Config, Cache, Owners) ->
    try
        typed_join(join(Name, Config, Cache, Owners))
    catch
        _:_ -> {error, {invalid, <<"MCP configuration is invalid">>}}
    end.

%% A joined server is its catalogue and how its connector starts: from the
%% client this preparation connected, or by dialling to check a saved one.
join(Name, Config, {Lookup, Save}, Owners) when is_binary(Name), is_map(Config) ->
    case ?SERVERS:valid_name(Name) of
        false ->
            {error, <<"MCP server name is invalid">>};
        true ->
            case 'albedo@harness@extensions@mcp@secrets':server(Name) of
                {ok, Secrets} ->
                    join_with_secrets(Name, Config, Secrets, {Lookup, Save}, Owners);
                Error ->
                    Error
            end
    end;
join(_, _, _, _) ->
    {error, <<"MCP server configuration is invalid">>}.

join_with_secrets(Name, Config, Secrets, Cache, Owners) ->
    case preparation_join(Name, Config, Secrets, Cache, Owners) of
        {ok, Joined} -> {ok, Joined};
        {error, unavailable} -> {unavailable, Name};
        {error, {needs_sign_in, Reason}} -> {needs_sign_in, Name, Reason};
        {error, {invalid, Reason}} -> {error, Reason}
    end.

preparation_join(Name, Config, Secrets, Cache, Owners) ->
    try
        ?PREPARATION:join(Name, Config, Secrets, Cache, Owners, fun preparation_connect/4)
    catch
        _:_ -> {error, {invalid, <<"MCP configuration is invalid">>}}
    end.

preparation_connect(Name, Config, Secrets, Owners) ->
    case connect(Name, Config, Secrets, Owners) of
        {ok, Server, Catalogue} -> {ok, {Server, Catalogue}};
        Failure -> typed_join(Failure)
    end.

typed_join({ok, Joined}) -> {ok, Joined};
typed_join({unavailable, _}) -> {error, unavailable};
typed_join({needs_sign_in, _, Reason}) -> {error, {needs_sign_in, Reason}};
typed_join({error, Reason}) -> {error, {invalid, Reason}}.

preparation_save(Server, Name, Fingerprint, Catalogue, Save) ->
    try Save(Name, Fingerprint, ?CATALOGUE:encode(Catalogue)) of
        _ -> {ok, nil}
    catch
        _:_ ->
            close_client(Server),
            {error, {invalid, <<"MCP configuration is invalid">>}}
    end.

%% Close cold clients that no connector has acknowledged yet.
close_joined(Joined) ->
    close_servers([Server || {_, _, _, _, {connected, Server, _, _}} <- Joined]),
    nil.

finish(Joined, Offline, Retry, Label, Owners) ->
    SortedOffline = lists:keysort(1, Offline),
    case ?PREPARATION:describe(Joined, SortedOffline, Label) of
        {ok, {Operations, Context, Unavailable, SignIn}} ->
            %% start_owned establishes both monitors before acknowledging ready.
            Watcher =
                try
                    watch([{Name, Config} || {Name, Config, _} <- SortedOffline], Retry, Owners)
                catch
                    Class:Reason:Stack ->
                        close_joined(Joined),
                        erlang:raise(Class, Reason, Stack)
                end,
            Servers = finish_links(Joined, Watcher, Owners, []),
            {ok, #{
                servers => Servers,
                operations => Operations,
                offline => Unavailable,
                sign_in => SignIn,
                watcher => Watcher,
                context => Context
            }};
        Error ->
            Error
    end.

finish_links(Joined, Watcher, Owners, Servers) ->
    Link = fun({Name, Config, Secrets, Catalogue, Start}) ->
        try link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners) of
            Server -> {ok, Server}
        catch
            _:_ -> {error, <<"MCP connector did not start">>}
        end
    end,
    Close = fun(Linked) -> close(#{servers => Linked ++ Servers, watcher => Watcher}) end,
    case ?PREPARATION:links(Joined, Link, Close) of
        {ok, Linked} -> lists:reverse(Servers) ++ Linked;
        {error, Reason} -> erlang:error({mcp_preparation, Reason})
    end.

open_server(Name, Config) when is_binary(Name), is_map(Config) ->
    case ?SERVERS:valid_name(Name) of
        false ->
            {error, <<"MCP server name is invalid">>};
        true ->
            case 'albedo@harness@extensions@mcp@secrets':server(Name) of
                {ok, Secrets} -> open_server_with_secrets(Name, Config, Secrets);
                Error -> Error
            end
    end;
open_server(_, _) ->
    {error, <<"MCP server configuration is invalid">>}.

open_server_with_secrets(Name, Config, Secrets) ->
    open_server_with_secrets(Name, Config, Secrets, self()).

open_server_with_secrets(Name, Config, Secrets, Owner) ->
    try
        {ok, {Startup, Call}} = ?SERVERS:timeouts(Config),
        {ok, Transport} = ?SERVERS:transport(Name, Config, Secrets),
        Started =
            case Owner of
                {Preparer, Runtime} -> ?CLIENT:start_owned(Transport, Startup, Preparer, Runtime);
                _ -> ?CLIENT:start(Transport, Startup, Owner)
            end,
        case Started of
            {ok, Client} ->
                {ok, #{
                    name => Name,
                    client => Client,
                    pid => ?CLIENT:pid(Client),
                    call_timeout => Call,
                    config => Config
                }};
            {error, {needs_sign_in, Reason}} ->
                {needs_sign_in, Name, Reason};
            {error, _} ->
                {unavailable, Name}
        end
    catch
        _:_ -> {unavailable, Name}
    end.

%% Starts the server and discovers what it offers.
connect(Name, Config, Secrets, Owner) ->
    case open_server_with_secrets(Name, Config, Secrets, Owner) of
        {ok, Server} ->
            case discover(Server) of
                {ok, Ops, Summary} ->
                    {ok, Server, {Ops, Summary}};
                {error, _} ->
                    close_servers([Server]),
                    {unavailable, Name}
            end;
        Unavailable ->
            Unavailable
    end.

%% Discovery through the catalogue's lifecycle entrypoint, which the
%% ownership tests instrument.
discover(#{name := Name, client := Client, call_timeout := Timeout, config := Config}) ->
    case ?CATALOGUE:discover_guarded(Name, Client, Timeout, Config) of
        {ok, {Operations, Summary}} -> {ok, Operations, Summary};
        {error, nil} -> {error, discovery_failed}
    end.

definitions(#{operations := Operations}) ->
    ?CATALOGUE:definitions(Operations).

context(#{context := Context}) -> Context.

%% Each closure in a composition is copied into every process that holds it,
%% so these two narrow the handle to what one closure uses.

%% What `observe` needs: the watcher.
observer(#{watcher := Watcher}) -> #{watcher => Watcher}.

%% What `close` needs: the connectors and the watcher.
closer(#{servers := Servers, watcher := Watcher}) -> #{servers => Servers, watcher => Watcher}.

call(#{servers := Servers, operations := Operations}, Advertised, ArgumentsJson) ->
    try
        Operation =
            case ?CATALOGUE:find(Operations, Advertised) of
                {ok, Found} -> Found;
                {error, nil} -> error(not_found)
            end,
        {operation, _, ServerName, _, _, _, _, _, _} = Operation,
        Link = find(name, ServerName, Servers),
        Arguments = json:decode(ArgumentsJson),
        true = is_map(Arguments),
        case client(Link) of
            {ok, Server} ->
                case timed_dispatch(Operation, Server, Arguments) of
                    {ok, Value} ->
                        ?DISPATCH:encode_result(Value);
                    {error, timeout} ->
                        {error,
                            <<"MCP request timed out; outcome unknown. Inspect effects before any retry.">>};
                    {error, {unauthorized, Reason}} ->
                        {error, ?DISPATCH:needs_sign_in(maps:get(name, Link), Reason)};
                    {error, _} ->
                        {error,
                            <<"MCP request failed; outcome unknown. Inspect effects before any retry.">>}
                end;
            {needs_sign_in, Reason} ->
                {error, ?DISPATCH:needs_sign_in(maps:get(name, Link), Reason)};
            unavailable ->
                {error, ?DISPATCH:unavailable(maps:get(name, Link))}
        end
    catch
        error:not_found -> {error, <<"MCP tool is unavailable">>};
        _:_ -> {error, <<"MCP request failed before dispatch">>}
    end.

timed_dispatch({operation, _, _, _, _, Timeout, _, _, _} = Operation, Server, Arguments) ->
    Parent = self(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        Result =
            try
                ?DISPATCH:dispatch(Operation, maps:get(client, Server), Arguments)
            catch
                _:_ -> {error, transport_lost}
            end,
        Parent ! {mcp_dispatch, self(), Result}
    end),
    receive
        {mcp_dispatch, Worker, Result} ->
            erlang:demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Worker, _} ->
            {error, transport_lost}
    after Timeout + 250 ->
        exit(Worker, kill),
        receive
            {'DOWN', Monitor, process, Worker, _} -> ok
        after 100 -> ok
        end,
        close_client(Server),
        {error, timeout}
    end.

find(Key, Name, Items) ->
    case lists:search(fun(Item) -> maps:get(Key, Item) =:= Name end, Items) of
        {value, Item} -> Item;
        false -> erlang:error(not_found)
    end.

adopt(#{servers := Servers, watcher := Watcher}) ->
    adopt_workers([maps:get(connector, Server) || Server <- Servers] ++ [Watcher]).

adopt_workers([]) ->
    {ok, nil};
adopt_workers([Pid | Rest]) ->
    Alias = erlang:monitor(process, Pid, [{alias, reply_demonitor}]),
    Pid ! {adopt, self(), Alias},
    Answer =
        receive
            {Alias, Result} -> Result;
            {'DOWN', Alias, process, Pid, _} -> {error, <<"MCP owner exited before adoption">>}
        after 5000 -> {error, <<"MCP adoption timed out">>}
        end,
    erlang:demonitor(Alias, [flush]),
    case Answer of
        {ok, nil} -> adopt_workers(Rest);
        Error -> Error
    end.

close(#{servers := Servers, watcher := Watcher}) ->
    Pids = [maps:get(connector, Server) || Server <- Servers] ++ [Watcher],
    Stops = [{erlang:monitor(process, Pid), Pid} || Pid <- Pids],
    [Pid ! stop || {_, Pid} <- Stops],
    Deadline = now_ms() + ?CLOSE_MS + 500,
    [await_stop(Pid, Monitor, Deadline) || {Monitor, Pid} <- Stops],
    nil;
close(_) ->
    nil.

await_stop(Pid, Monitor, Deadline) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after max(0, Deadline - now_ms()) ->
        %% A killed connector's clients close asynchronously on their owner DOWN.
        exit(Pid, kill),
        receive
            {'DOWN', Monitor, process, Pid, _} -> ok
        after ?CLOSE_MS ->
            error_logger:error_msg("MCP cleanup unconfirmed for ~p~n", [Pid]),
            erlang:demonitor(Monitor, [flush])
        end
    end.

%% The monitors exist before initialization can transfer a client or report readiness.
start_owned({Preparer, Runtime}, Initialise, Run) ->
    Parent = self(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Lifetime = #{
            preparer => erlang:monitor(process, Preparer),
            runtime_monitor => erlang:monitor(process, Runtime),
            runtime => Runtime
        },
        State = Initialise(),
        Parent ! {ready, self()},
        awaiting_adoption(State, Lifetime, Run)
    end),
    receive
        {ready, Pid} ->
            erlang:demonitor(Monitor, [flush]),
            Pid;
        {'DOWN', Monitor, process, Pid, Reason} ->
            erlang:error({mcp_start_failed, Reason})
    after 5000 ->
        exit(Pid, kill),
        await_stop(Pid, Monitor, now_ms() + ?CLOSE_MS),
        erlang:error(mcp_start_timeout)
    end.

awaiting_adoption(
    State,
    #{
        preparer := Preparer,
        runtime_monitor := RuntimeMonitor,
        runtime := Runtime
    } = Lifetime,
    Run
) ->
    receive
        {adopt, Runtime, Alias} ->
            erlang:demonitor(Preparer, [flush]),
            Alias ! {Alias, {ok, nil}},
            Run(State, Lifetime#{preparer := none});
        {adopt, _, Alias} ->
            Alias ! {Alias, {error, <<"MCP adoption caller is not its runtime">>}},
            awaiting_adoption(State, Lifetime, Run);
        {'DOWN', Ref, process, _, _} when Ref =:= Preparer; Ref =:= RuntimeMonitor ->
            stop_owned(State);
        stop ->
            stop_owned(State)
    end.

stop_owned(#{policy := _} = State) -> stop_connector(State);
stop_owned(_) -> ok.

%% One server's connection for one handle. Calls wait while it dials; a
%% client that drops is dialled again by the next call. A `check` start dials
%% once adopted to confirm the saved catalogue, and a server that says a list
%% changed is discovered again; either saves and reports a catalogue that
%% changed so the watcher can refresh the session.
link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners) ->
    {ok, {Startup, Call}} = ?SERVERS:timeouts(Config),
    Wait = Startup + Call,
    Connector = start_owned(
        Owners,
        fun() ->
            {_, _, Fingerprint, Save} = Start,
            State = #{
                name => Name,
                config => Config,
                secrets => Secrets,
                watcher => Watcher,
                known => {Catalogue, Fingerprint, Save},
                policy => ?CONNECTOR:new()
            },
            case Start of
                {connected, #{client := Client} = Server, _, _} ->
                    case ?CLIENT:transfer(Client, self()) of
                        {ok, nil} ->
                            held(State, Server);
                        {error, nil} ->
                            close_client(Server),
                            erlang:error(client_transfer_failed)
                    end;
                _ ->
                    State
            end
        end,
        fun(State, Lifetime) ->
            Adopted = State#{policy := ?CONNECTOR:adopt(maps:get(policy, State))},
            Next =
                case Start of
                    {check, _, _, _} -> dial(Adopted, Start);
                    _ -> Adopted
                end,
            connector(Next#{lifetime => Lifetime})
        end
    ),
    #{name => Name, connector => Connector, wait => Wait}.

client(#{connector := Connector, wait := Wait}) ->
    Alias = erlang:monitor(process, Connector, [{alias, reply_demonitor}]),
    Connector ! {client, Alias},
    Answer =
        receive
            {Alias, Result} -> Result;
            {'DOWN', Alias, process, Connector, _} -> unavailable
        after Wait -> unavailable
        end,
    erlang:demonitor(Alias, [flush]),
    Answer.

held(State, #{client := Client, pid := Pid} = Server) ->
    Self = self(),
    ?CLIENT:on_change(Client, fun() ->
        Self ! {list_changed, Pid},
        nil
    end),
    State#{
        policy := ?CONNECTOR:hold(
            maps:get(policy, State),
            {Server, erlang:monitor(process, Pid)}
        )
    }.

%% Discovers the held server again in the background; a change reported
%% meanwhile runs it once more afterwards. Dial and refresh workers are linked
%% to the trapping connector so none outlives a killed one, and monitored so a
%% worker that dies without a result still settles its attempt.
refresh(#{policy := Policy} = State) ->
    {Next, Start} = ?CONNECTOR:request_refresh(Policy),
    case Start of
        true -> start_refresh(State#{policy := Next});
        false -> State#{policy := Next}
    end.

start_refresh(
    #{
        policy := Policy,
        known := {Expected, Fingerprint, Save},
        name := Name,
        watcher := Watcher
    } = State
) ->
    {some, {Server, _}} = ?CONNECTOR:connection(Policy),
    Self = self(),
    Attempt = make_ref(),
    {Pid, Monitor} = spawn_opt(
        fun() ->
            Found =
                case discover(Server) of
                    {ok, Ops, Summary} when {Ops, Summary} =:= Expected -> none;
                    {ok, Ops, Summary} ->
                        Save(
                            Name, Fingerprint, ?CATALOGUE:encode({Ops, Summary})
                        ),
                        Watcher ! {changed, Name},
                        {Ops, Summary};
                    {error, _} ->
                        none
                end,
            Self ! {refreshed, Attempt, Found}
        end,
        [link, monitor]
    ),
    State#{policy := ?CONNECTOR:refresh_started(Policy, Attempt, {Pid, Monitor})}.

refreshed(none, State) ->
    State;
refreshed(Catalogue, #{known := {_, Fingerprint, Save}} = State) ->
    State#{known := {Catalogue, Fingerprint, Save}}.

dial(State, Purpose) ->
    Self = self(),
    Attempt = make_ref(),
    #{name := Name, config := Config, secrets := Secrets, watcher := Watcher} = State,
    {Pid, Monitor} = spawn_opt(
        fun() ->
            ConnectorMonitor = erlang:monitor(process, Self),
            %% Until accepted, the client must die with this attempt, not wait
            %% for the longer-lived connector to end.
            Result = dialled(Name, Config, Secrets, Purpose, Watcher, self()),
            Self ! {dialled, Attempt, Result},
            receive
                {dial_accepted, Attempt} -> erlang:demonitor(ConnectorMonitor, [flush]);
                {'DOWN', ConnectorMonitor, process, Self, _} -> ok
            end
        end,
        [link, monitor]
    ),
    State#{policy := ?CONNECTOR:dial_started(maps:get(policy, State), Attempt, {Pid, Monitor})}.

dialled(Name, Config, Secrets, {check, Expected, Fingerprint, Save}, Watcher, Owner) ->
    case connect(Name, Config, Secrets, Owner) of
        {ok, Server, Expected} ->
            {ok, Server, Expected};
        {ok, Server, Catalogue} ->
            try Save(Name, Fingerprint, ?CATALOGUE:encode(Catalogue)) of
                _ ->
                    Watcher ! {changed, Name},
                    {ok, Server, Catalogue}
            catch
                Class:Reason:Stack ->
                    close_client(Server),
                    erlang:raise(Class, Reason, Stack)
            end;
        _ ->
            unavailable
    end;
dialled(Name, Config, Secrets, redial, _, Owner) ->
    open_server_with_secrets(Name, Config, Secrets, Owner).

connector(
    #{
        policy := Policy,
        lifetime := #{
            preparer := Preparer,
            runtime_monitor := RuntimeMonitor,
            runtime := Runtime
        }
    } = State
) ->
    Client = ?CONNECTOR:connection(Policy),
    Dialler = ?CONNECTOR:dial_attempt(Policy),
    Refresh = ?CONNECTOR:refresh_attempt(Policy),
    ClientMonitor =
        case Client of
            {some, {_, CM}} -> CM;
            none -> none
        end,
    DialMonitor =
        case Dialler of
            {some, {_, {_, DM}}} -> DM;
            none -> none
        end,
    RefreshMonitor =
        case Refresh of
            {refreshing, _, {_, RM}, _} -> RM;
            idle -> none
        end,
    receive
        {adopt, Runtime, Alias} ->
            Alias ! {Alias, {ok, nil}},
            connector(State);
        {adopt, _, Alias} ->
            Alias ! {Alias, {error, <<"MCP adoption caller is not its runtime">>}},
            connector(State);
        {'DOWN', Ref, process, _, _} when Ref =:= Preparer; Ref =:= RuntimeMonitor ->
            stop_connector(State);
        {client, Alias} ->
            {Next, Action} = ?CONNECTOR:request(Policy, Alias),
            case Action of
                {available, {Server, _}} ->
                    Alias ! {Alias, {ok, Server}},
                    connector(State#{policy := Next});
                start_dial ->
                    connector(dial(State#{policy := Next}, redial));
                waiting ->
                    connector(State#{policy := Next});
                unavailable ->
                    Alias ! {Alias, unavailable},
                    connector(State#{policy := Next})
            end;
        {dialled, Attempt, Result} ->
            case ?CONNECTOR:accepts_dial(Policy, Attempt) of
                true ->
                    {some, {Attempt, {DiallerPid, Monitor}}} = Dialler,
                    Accepted = transfer_dial_client(Result),
                    DiallerPid ! {dial_accepted, Attempt},
                    erlang:demonitor(Monitor, [flush]),
                    connector(install_dial(Accepted, State));
                false ->
                    close_dial_result(Result),
                    connector(State)
            end;
        {'DOWN', DialMonitor, process, _, _} ->
            answer_waiters(?CONNECTOR:waiters(Policy), unavailable),
            connector(State#{policy := ?CONNECTOR:dial_finished(Policy)});
        {'DOWN', ClientMonitor, process, _, _} ->
            stop_refresh_attempt(Refresh),
            connector(State#{policy := ?CONNECTOR:connection_lost(Policy)});
        {list_changed, Pid} ->
            case Client of
                {some, {#{pid := Pid}, _}} -> connector(refresh(State));
                _ -> connector(State)
            end;
        {refreshed, Attempt, Found} ->
            case ?CONNECTOR:refresh_finished(Policy, Attempt) of
                {_, obsolete} ->
                    connector(State);
                {Next, Completion} ->
                    {refreshing, Attempt, {_, Monitor}, _} = Refresh,
                    erlang:demonitor(Monitor, [flush]),
                    Updated = refreshed(Found, State#{policy := Next}),
                    connector(
                        case Completion of
                            repeat -> refresh(Updated);
                            finished -> Updated
                        end
                    )
            end;
        {'DOWN', RefreshMonitor, process, _, _} ->
            connector(State#{policy := ?CONNECTOR:refresh_failed(Policy)});
        {'EXIT', _, _} ->
            connector(State);
        stop ->
            stop_connector(State)
    end.

%% Keep the attempt alive until its client has acknowledged its new owner.
transfer_dial_client({ok, Server, Catalogue}) ->
    case transfer_dial_client({ok, Server}) of
        {ok, Server} -> {ok, Server, Catalogue};
        Failed -> Failed
    end;
transfer_dial_client({ok, #{client := Client} = Server}) ->
    try ?CLIENT:transfer(Client, self()) of
        {ok, nil} ->
            {ok, Server};
        {error, nil} ->
            close_client(Server),
            unavailable
    catch
        _:_ ->
            close_client(Server),
            unavailable
    end;
transfer_dial_client(Result) ->
    Result.

install_dial({ok, Server}, State) ->
    Policy = maps:get(policy, State),
    Held = held(State#{policy := ?CONNECTOR:dial_finished(Policy)}, Server),
    answer_waiters(?CONNECTOR:waiters(Policy), {ok, Server}),
    Held;
install_dial({ok, Server, Catalogue}, State) ->
    install_dial({ok, Server}, refreshed(Catalogue, State));
install_dial(Failed, State) ->
    Answer =
        case Failed of
            {needs_sign_in, _, Reason} -> {needs_sign_in, Reason};
            _ -> unavailable
        end,
    Policy = maps:get(policy, State),
    answer_waiters(?CONNECTOR:waiters(Policy), Answer),
    State#{policy := ?CONNECTOR:dial_finished(Policy)}.

answer_waiters(Waiters, Answer) -> [Alias ! {Alias, Answer} || Alias <- Waiters].

close_dial_result({ok, Server}) -> close_client(Server);
close_dial_result({ok, Server, _}) -> close_client(Server);
close_dial_result(_) -> ok.

stop_connector(#{policy := Policy}) ->
    Closing = ?CONNECTOR:closing(Policy),
    answer_waiters(?CONNECTOR:waiters(Closing), unavailable),
    case ?CONNECTOR:dial_attempt(Closing) of
        {some, {Attempt, {Pid, Monitor}}} -> stop_attempt({Attempt, Pid, Monitor});
        none -> ok
    end,
    stop_refresh_attempt(?CONNECTOR:refresh_attempt(Closing)),
    case ?CONNECTOR:connection(Closing) of
        {some, {Server, _}} -> close_client(Server);
        none -> ok
    end,
    close_pending_dials().

stop_refresh_attempt(idle) ->
    ok;
stop_refresh_attempt({refreshing, Attempt, {Pid, Monitor}, _}) ->
    stop_attempt({Attempt, Pid, Monitor}).

stop_attempt({_, Pid, Monitor}) ->
    exit(Pid, kill),
    await_stop(Pid, Monitor, now_ms() + ?CLOSE_MS).

close_pending_dials() ->
    receive
        {dialled, _, Result} ->
            close_dial_result(Result),
            close_pending_dials()
    after 0 -> ok
    end.

close_servers(Servers) -> lists:foreach(fun close_client/1, Servers).

close_client(#{client := Client, pid := Pid}) ->
    Monitor = erlang:monitor(process, Pid),
    ?CLIENT:close(Client),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after ?CLOSE_MS ->
        exit(Pid, kill),
        receive
            {'DOWN', Monitor, process, Pid, _} -> ok
        after ?CLOSE_MS -> error_logger:error_msg("MCP client cleanup unconfirmed for ~p~n", [Pid])
        end
    end,
    erlang:demonitor(Monitor, [flush]),
    ok.

%% The servers that were configured and enabled but could not be reached.
offline(#{offline := Offline}) -> Offline.

%% The servers left out because they need the user to sign in.
sign_in(#{sign_in := Names}) -> Names.

probe(Name, Config) ->
    case open_server(Name, Config) of
        {ok, Server} ->
            close_servers([Server]),
            true;
        _ ->
            false
    end.

%% A server that asks for a sign-in is saved, so the user can sign in to it.
check_candidate(Name, Config, Secrets) ->
    case maps:get(<<"enabled">>, Config, true) of
        false ->
            {ok, nil};
        true ->
            case open_server_with_secrets(Name, Config, Secrets) of
                {ok, Server} ->
                    close_servers([Server]),
                    {ok, nil};
                {needs_sign_in, _, _} ->
                    {ok, nil};
                _ ->
                    {error, ?DISPATCH:unavailable(Name)}
            end
    end.

%% Tells the handle's watcher what its session just did. `Refresh` takes the
%% reason a server is back and asks the session to prepare its tools again.
observe(#{watcher := Watcher}, TurnEnded, Refresh) when is_pid(Watcher) ->
    Watcher ! {event, TurnEnded, Refresh},
    nil;
observe(_, _, _) ->
    nil.

%% Servers that were offline at preparation are probed when the session shows
%% activity, never on a timer, so an idle daemon does not poll a dead host.
%% Probes back off after each failure. A server found up, or one whose
%% connector found its catalogue changed, waits for a turn to end and then
%% asks for the refresh, repeating until the session takes it (which closes
%% this handle and with it the watcher).
watch(Offline, Retry, Owners) ->
    start_owned(Owners, fun() -> watcher end, fun(_, Lifetime) ->
        watch_events(Offline, ?WATCHER:new(Retry, now_ms()), Lifetime)
    end).

watch_events(
    Offline,
    Policy,
    #{preparer := Preparer, runtime_monitor := RuntimeMonitor, runtime := Runtime} = Lifetime
) ->
    receive
        {'DOWN', Ref, process, _, _} when Ref =:= Preparer; Ref =:= RuntimeMonitor -> ok;
        {adopt, Runtime, Alias} ->
            Alias ! {Alias, {ok, nil}},
            watch_events(Offline, Policy, Lifetime);
        {adopt, _, Alias} ->
            Alias ! {Alias, {error, <<"MCP adoption caller is not its runtime">>}},
            watch_events(Offline, Policy, Lifetime);
        stop ->
            ok;
        {changed, Name} ->
            watch_events(Offline, ?WATCHER:changed(Policy, Name), Lifetime);
        {event, TurnEnded, Refresh} ->
            Ended = folded_events(TurnEnded),
            Next = maybe_probe(Offline, Policy),
            case ?WATCHER:refresh_reason(Next, Ended) of
                {some, Reason} -> Refresh(Reason);
                none -> ok
            end,
            watch_events(Offline, Next, Lifetime)
    end.

%% Keep mailbox selection native; the policy decides how queued activity folds.
%% As before, the first event supplies the callback for the entire burst.
folded_events(TurnEnded) ->
    receive
        {event, Later, _} -> folded_events(?WATCHER:coalesce(TurnEnded, Later))
    after 0 -> TurnEnded
    end.

maybe_probe(Offline, Policy) ->
    case ?WATCHER:should_probe(Policy, Offline =/= [], now_ms()) of
        false ->
            Policy;
        true ->
            Back = [Name || {Name, Config} <- Offline, probe(Name, Config)],
            ?WATCHER:probed(Policy, Back, now_ms())
    end.

now_ms() -> erlang:monotonic_time(millisecond).
