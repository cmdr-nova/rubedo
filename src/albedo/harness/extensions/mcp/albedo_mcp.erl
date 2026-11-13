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
    adopt/1,
    url_allowed/1,
    validate_settings/3
]).

-define(CATALOGUE, 'albedo@harness@extensions@mcp@catalogue').
-define(PARAM_HEADERS, 'albedo@harness@extensions@mcp@param_headers').

-define(CLIENT, 'albedo@harness@extensions@mcp@client').

-define(DEFAULT_STARTUP_MS, 20000).
-define(DEFAULT_CALL_MS, 60000).
-define(CLOSE_MS, 2500).
-define(DEFAULT_RETRY_MS, 30000).
-define(RETRY_CEILING, 20).
-define(SAFE_ENV, ["HOME", "PATH", "TMPDIR", "TEMP", "TMP", "SystemRoot", "WINDIR"]).

%% `Lookup(Name, Fingerprint)` answers a server's last saved catalogue and
%% `Save(Name, Fingerprint, Catalogue)` replaces it. A server with a saved
%% catalogue is advertised from it at once and dials in the background; one
%% without connects here, since nothing else can say what it offers.
prepare(ConfigJson, Ledger, Session, Lookup, Save, Preparer, Runtime) ->
    try
        Config = json:decode(ConfigJson),
        Servers = maps:get(<<"servers">>, Config, #{}),
        true = is_map(Servers),
        Retry = positive_ms(maps:get(<<"retryMs">>, Config, ?DEFAULT_RETRY_MS)),
        Candidates = lists:sort(maps:to_list(Servers)),
        Selection =
            case Candidates of
                [] -> none;
                _ -> {some, {Ledger, Session}}
            end,
        case 'albedo@harness@capabilities':load(albedo_extension_settings:home(), Selection) of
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
        Servers = json:decode(ServersJson),
        true = is_list(Servers),
        Candidates = [overlay_candidate(Server, Workspace) || Server <- Servers],
        case join_overlay(Candidates, [], {Lookup, Save}, {Preparer, Runtime}) of
            {ok, Joined} ->
                finish(
                    Joined,
                    [],
                    ?DEFAULT_RETRY_MS,
                    <<"The editor's MCP servers">>,
                    {Preparer, Runtime}
                );
            Error ->
                Error
        end
    catch
        _:_ -> {error, <<"editor MCP servers are invalid">>}
    end.

overlay_candidate(
    #{
        <<"name">> := Name,
        <<"command">> := Command,
        <<"args">> := Args,
        <<"env">> := Env
    },
    Workspace
) when
    is_binary(Name), is_binary(Command), is_list(Args), is_list(Env)
->
    Literal = maps:from_list([
        {N, V}
     || #{<<"name">> := N, <<"value">> := V} <- Env,
        is_binary(N),
        is_binary(V)
    ]),
    Config = #{
        <<"type">> => <<"stdio">>,
        <<"command">> => Command,
        <<"args">> => Args,
        <<"cwd">> => Workspace
    },
    {Name, Config, #{<<"env">> => Literal}}.

%% Probe with no saved catalogue or global writes. A rejected candidate owns
%% no cache entries, and every connection closes before returning its values.
probe_overlay(ServersJson, Workspace) ->
    try
        Candidates = [overlay_candidate(Server, Workspace) || Server <- json:decode(ServersJson)],
        Cache = {fun(_, _) -> none end, fun(_, _, _) -> nil end},
        case join_overlay(Candidates, [], Cache, self()) of
            {ok, Joined} ->
                try
                    {ok, [
                        {Name, fingerprint(Config, Secrets),
                            albedo_mcp_catalogue:encode_catalogue(Catalogue)}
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

join_overlay([], Joined, _, _) ->
    {ok, lists:reverse(Joined)};
join_overlay([{Name, Config, Secrets} | Rest], Joined, Cache, Owners) ->
    case join_with_secrets(Name, Config, Secrets, Cache, Owners) of
        {ok, Joining} ->
            join_overlay(Rest, [Joining | Joined], Cache, Owners);
        _ ->
            close_joined(Joined),
            {error, <<"editor MCP server ", Name/binary, " did not start">>}
    end.

open_servers(Candidates, Preferences, Retry, Cache, Owners) ->
    open_servers(Candidates, [], [], Preferences, Retry, Cache, Owners).

%% A server that cannot start, or that needs the user to sign in, is left
%% out and named; one that is badly configured still fails the whole
%% preparation.
open_servers([], Joined, Offline, _, Retry, _, Owners) ->
    finish(
        lists:reverse(Joined), lists:reverse(Offline), Retry, <<"Configured MCP servers">>, Owners
    );
open_servers([{Name, Config} | Rest], Joined, Offline, Preferences, Retry, Cache, Owners) ->
    case
        {
            maps:get(<<"enabled">>, Config, true),
            'albedo@harness@capabilities':enabled(Preferences, <<"mcp">>, Name)
        }
    of
        {true, {ok, true}} ->
            case join(Name, Config, Cache, Owners) of
                {ok, Server} ->
                    open_servers(
                        Rest, [Server | Joined], Offline, Preferences, Retry, Cache, Owners
                    );
                {unavailable, _} ->
                    open_servers(
                        Rest,
                        Joined,
                        [{Name, Config, unavailable} | Offline],
                        Preferences,
                        Retry,
                        Cache,
                        Owners
                    );
                {needs_sign_in, _, Reason} ->
                    open_servers(
                        Rest,
                        Joined,
                        [{Name, Config, {needs_sign_in, Reason}} | Offline],
                        Preferences,
                        Retry,
                        Cache,
                        Owners
                    );
                {error, Reason} ->
                    close_joined(Joined),
                    {error, Reason}
            end;
        {false, _} ->
            open_servers(Rest, Joined, Offline, Preferences, Retry, Cache, Owners);
        {_, {ok, false}} ->
            open_servers(Rest, Joined, Offline, Preferences, Retry, Cache, Owners);
        {_, {error, Reason}} ->
            close_joined(Joined),
            {error, Reason}
    end.

%% A joined server is its catalogue and how its connector starts: from the
%% client this preparation connected, or by dialling to check a saved one.
join(Name, Config, {Lookup, Save}, Owners) when is_binary(Name), is_map(Config) ->
    case valid_name(Name) of
        false ->
            {error, <<"MCP server name is invalid">>};
        true ->
            case albedo_mcp_credentials:server(Name) of
                {ok, Secrets} ->
                    join_with_secrets(Name, Config, Secrets, {Lookup, Save}, Owners);
                Error ->
                    Error
            end
    end;
join(_, _, _, _) ->
    {error, <<"MCP server configuration is invalid">>}.

join_with_secrets(Name, Config, Secrets, {Lookup, Save}, Owners) ->
    Fingerprint = fingerprint(Config, Secrets),
    case albedo_mcp_catalogue:saved(Lookup(Name, Fingerprint)) of
        {ok, Catalogue} ->
            {ok, {Name, Config, Secrets, Catalogue, {check, Catalogue, Fingerprint, Save}}};
        none ->
            case connect(Name, Config, Secrets, Owners) of
                {ok, Server, Catalogue} ->
                    try Save(Name, Fingerprint, albedo_mcp_catalogue:encode_catalogue(Catalogue)) of
                        _ ->
                            {ok,
                                {Name, Config, Secrets, Catalogue,
                                    {connected, Server, Fingerprint, Save}}}
                    catch
                        Class:Reason:Stack ->
                            close_client(Server),
                            erlang:raise(Class, Reason, Stack)
                    end;
                Unavailable ->
                    Unavailable
            end
    end.

%% Close what `join` connected before any connector took it over.
close_joined(Joined) ->
    close_servers([Server || {_, _, _, _, {connected, Server, _, _}} <- Joined]).

finish(Joined, Offline1, Retry, Label, Owners) ->
    Offline0 = lists:keysort(1, Offline1),
    Offline = [{Name, Config} || {Name, Config, _} <- Offline0],
    SignIn = [{Name, Reason} || {Name, _, {needs_sign_in, Reason}} <- Offline0],
    Catalogues = [{Name, Ops, Summary} || {Name, _, _, {Ops, Summary}, _} <- Joined],
    Operations = lists:append([Ops || {_, Ops, _} <- Catalogues]),
    Context =
        ?CATALOGUE:catalogue_context(Label, Catalogues) ++
            [
                <<"MCP server '", Name/binary, "' needs the user to sign in (", Reason/binary,
                    "); its tools join once they sign in from the MCP settings.">>
             || {Name, Reason} <- SignIn
            ],
    case ?CATALOGUE:valid(Operations) of
        true ->
            Watcher = watch(Offline, Retry, Owners),
            Servers = finish_links(Joined, Watcher, Owners, []),
            {ok, #{
                servers => Servers,
                operations => Operations,
                offline => [N || {N, _} <- Offline, not lists:keymember(N, 1, SignIn)],
                sign_in => [N || {N, _} <- SignIn],
                watcher => Watcher,
                context => iolist_to_binary(lists:join("\n", Context))
            }};
        false ->
            close_joined(Joined),
            {error, <<"MCP catalogue is too large or ambiguous">>}
    end.

finish_links([], _, _, Servers) ->
    lists:reverse(Servers);
finish_links([{Name, Config, Secrets, Catalogue, Start} | Rest], Watcher, Owners, Servers) ->
    try link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners) of
        Server -> finish_links(Rest, Watcher, Owners, [Server | Servers])
    catch
        Class:Reason:Stack ->
            close(#{servers => Servers, watcher => Watcher}),
            close_joined([{Name, Config, Secrets, Catalogue, Start} | Rest]),
            erlang:raise(Class, Reason, Stack)
    end.

open_server(Name, Config) when is_binary(Name), is_map(Config) ->
    case valid_name(Name) of
        false ->
            {error, <<"MCP server name is invalid">>};
        true ->
            case albedo_mcp_credentials:server(Name) of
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
        Startup = positive_ms(maps:get(<<"startupTimeoutMs">>, Config, ?DEFAULT_STARTUP_MS)),
        Call = positive_ms(maps:get(<<"callTimeoutMs">>, Config, ?DEFAULT_CALL_MS)),
        Transport = transport(Name, Config, Secrets),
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
            case albedo_mcp_catalogue:discover(Server) of
                {ok, Ops, Summary} ->
                    {ok, Server, {Ops, Summary}};
                {error, _} ->
                    close_servers([Server]),
                    {unavailable, Name}
            end;
        Unavailable ->
            Unavailable
    end.

%% Names one server's configuration and credentials, so a saved catalogue
%% is only trusted for the setup that produced it.
%% A sign-in's tokens change on every refresh, so they are left out, and so is
%% the `tools` class, which changes how a catalogue is shown, not what it is.
fingerprint(Config, Secrets) ->
    Stable = maps:remove(<<"oauth">>, Secrets),
    Server = maps:remove(<<"tools">>, Config),
    binary:encode_hex(
        crypto:hash(sha256, term_to_binary({Server, Stable}, [deterministic])), lowercase
    ).

%% The client's transport: an https server is reached through the provider
%% transport, verified against albedo_trust's roots. An HTTP server without
%% an authorization header of its own may sign in with OAuth.
transport(Name, #{<<"type">> := <<"http">>, <<"url">> := Url} = Config, Secrets) when
    is_binary(Url), byte_size(Url) > 0
->
    case url_allowed(Url) of
        true -> ok;
        false -> erlang:error(unsafe_url)
    end,
    Headers = http_headers(Config, Secrets),
    Auth =
        case
            lists:keymember(<<"authorization">>, 1, [{string:lowercase(K), V} || {K, V} <- Headers])
        of
            true -> none;
            false -> {some, oauth(Name, Url)}
        end,
    {http, Url, Headers, Auth};
transport(_, #{<<"type">> := <<"stdio">>, <<"command">> := Command} = Config, Secrets) when
    is_binary(Command), byte_size(Command) > 0
->
    Args = string_list(maps:get(<<"args">>, Config, [])),
    Cwd = optional_binary(maps:get(<<"cwd">>, Config, null)),
    {stdio, executable(<<"python3">>), [launcher(), Cwd, executable(Command) | Args],
        scoped_env(maps:get(<<"env">>, Config, #{}), maps:get(<<"env">>, Secrets, #{}))};
transport(_, _, _) ->
    erlang:error(invalid_transport).

%% The client.Auth for one server's OAuth sign-in in this daemon's home.
oauth(Name, Url) ->
    Home = albedo_extension_settings:home(),
    {auth, fun(Refused) -> albedo_mcp_oauth:access(Home, Name, Url, Refused) end, fun(
        Status, Challenge
    ) ->
        albedo_mcp_oauth:challenged(Home, Name, Url, Status, Challenge)
    end}.

url_allowed(Url) ->
    try
        Parsed = uri_string:parse(Url),
        Scheme = maps:get(scheme, Parsed, undefined),
        Host = maps:get(host, Parsed, <<>>),
        (Scheme =:= <<"https">> orelse Scheme =:= <<"http">>) andalso
            is_binary(Host) andalso Host =/= <<>> andalso
            maps:get(userinfo, Parsed, undefined) =:= undefined andalso
            maps:get(fragment, Parsed, undefined) =:= undefined
    catch
        _:_ -> false
    end.

http_headers(Config, Secrets) ->
    Raw = maps:get(<<"headers">>, Config, #{}),
    true = is_map(Raw),
    Resolved = maps:fold(
        fun(Name, Ref, Acc) ->
            set_header(Name, env_reference(Ref), Acc)
        end,
        [],
        Raw
    ),
    Saved = maps:get(<<"headers">>, Secrets, #{}),
    true = is_map(Saved),
    SavedHeaders = maps:fold(fun set_header/3, Resolved, Saved),
    case
        {
            maps:get(<<"bearerTokenEnvVar">>, Config, null),
            maps:get(<<"bearerToken">>, Secrets, null)
        }
    of
        {null, null} ->
            SavedHeaders;
        {Name, null} when is_binary(Name) -> with_bearer(required_env(Name), SavedHeaders);
        {null, Token} when is_binary(Token), byte_size(Token) > 0 ->
            with_bearer(Token, SavedHeaders);
        _ ->
            erlang:error(invalid_auth)
    end.

with_bearer(Token, Headers) ->
    set_header(<<"authorization">>, <<"Bearer ", Token/binary>>, Headers).

set_header(Name, Value, Headers) when is_binary(Name), is_binary(Value) ->
    true = valid_header(Name),
    false = contains_newline(Value),
    [{Name, Value} | lists:keydelete(Name, 1, Headers)].

valid_header(Name) ->
    re:run(Name, <<"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$">>, [{capture, none}]) =:= match.
contains_newline(Value) ->
    binary:match(Value, [<<"\n">>, <<"\n">>]) =/= nomatch.

scoped_env(Raw, Secrets) when is_map(Raw), is_map(Secrets) ->
    Added = maps:fold(
        fun(Target, Ref, Acc) when is_binary(Target) ->
            [{binary_to_list(Target), binary_to_list(env_reference(Ref))} | Acc]
        end,
        [],
        Raw
    ),
    Saved = maps:fold(
        fun(Target, Value, Acc) when
            is_binary(Target), is_binary(Value)
        ->
            true = valid_env_name(Target),
            [{binary_to_list(Target), binary_to_list(Value)} | Acc]
        end,
        [],
        Secrets
    ),
    %% A port applies its env list in order, and a later {Name, false} unsets a
    %% name an earlier entry set. A server given the daemon's own variable name
    %% is the normal case, and that name is in the removal list: removals go
    %% first, and never name a variable this server was given.
    Given = [Name || {Name, _} <- Added ++ Saved],
    Removed = [
        {Name, false}
     || Entry <- os:env(),
        Name <- [env_name(Entry)],
        not lists:member(Name, ?SAFE_ENV),
        not lists:member(Name, Given)
    ],
    Removed ++ Added ++ Saved;
scoped_env(_, _) ->
    erlang:error(invalid_env).

valid_env_name(Name) ->
    re:run(Name, <<"^[A-Za-z_][A-Za-z_0-9]*$">>, [{capture, none}]) =:= match.

env_name({Name, _}) when is_list(Name) -> Name;
env_name(Entry) when is_list(Entry) -> hd(string:split(Entry, "=", leading)).

env_reference(#{<<"env">> := Name} = Ref) when map_size(Ref) =:= 1, is_binary(Name) ->
    required_env(Name);
env_reference(Value) when is_binary(Value) -> Value;
env_reference(_) ->
    erlang:error(invalid_env_reference).

required_env(Name) ->
    case os:getenv(binary_to_list(Name)) of
        false -> erlang:error(missing_environment);
        Value -> unicode:characters_to_binary(Value)
    end.

launcher() ->
    case albedo_code:priv_dir() of
        {error, _} -> erlang:error(no_priv_dir);
        Dir -> unicode:characters_to_binary(filename:join([Dir, "python", "mcp_stdio.py"]))
    end.

executable(Command) ->
    Value = binary_to_list(Command),
    case filename:pathtype(Value) of
        absolute ->
            case filelib:is_regular(Value) of
                true -> Command;
                false -> erlang:error(no_executable)
            end;
        _ ->
            case os:find_executable(Value) of
                false -> erlang:error(no_executable);
                Path -> unicode:characters_to_binary(Path)
            end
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
                        encode_result(Value);
                    {error, timeout} ->
                        {error,
                            <<"MCP request timed out; outcome unknown. Inspect effects before any retry.">>};
                    {error, {unauthorized, Reason}} ->
                        {error, needs_sign_in(maps:get(name, Link), Reason)};
                    {error, _} ->
                        {error,
                            <<"MCP request failed; outcome unknown. Inspect effects before any retry.">>}
                end;
            {needs_sign_in, Reason} ->
                {error, needs_sign_in(maps:get(name, Link), Reason)};
            unavailable ->
                {error, unavailable(maps:get(name, Link))}
        end
    catch
        error:not_found -> {error, <<"MCP tool is unavailable">>};
        _:_ -> {error, <<"MCP request failed before dispatch">>}
    end.

encode_result(Value) ->
    Encoded = iolist_to_binary(json:encode(Value)),
    case byte_size(Encoded) =< 4194304 of
        true -> {ok, Encoded};
        false -> {error, <<"MCP result exceeded the safe output limit">>}
    end.

timed_dispatch({operation, _, _, _, _, Timeout, _, _, _} = Operation, Server, Arguments) ->
    Parent = self(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        Result =
            try
                dispatch(Operation, Server, Arguments)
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

dispatch(
    {operation, _, _, tool, Raw, Timeout, _, _, ParamHeaders}, #{client := Client}, Arguments
) ->
    Params = iolist_to_binary(json:encode(#{<<"name">> => Raw, <<"arguments">> => Arguments})),
    Headers = ?PARAM_HEADERS:values(ParamHeaders, Arguments),
    ?CLIENT:request_with(Client, <<"tools/call">>, Params, Headers, Timeout);
dispatch({operation, _, _, resource, _, Timeout, _, _, _}, Server, #{<<"uri">> := Uri}) when
    is_binary(Uri)
->
    request(Server, <<"resources/read">>, #{<<"uri">> => Uri}, Timeout);
dispatch({operation, _, _, prompt, _, Timeout, _, _, _}, Server, #{<<"name">> := Name} = Args) when
    is_binary(Name)
->
    PromptArgs = maps:get(<<"arguments">>, Args, #{}),
    true = is_map(PromptArgs),
    request(
        Server, <<"prompts/get">>, #{<<"name">> => Name, <<"arguments">> => PromptArgs}, Timeout
    );
dispatch(_, _, _) ->
    {error, invalid_arguments}.

request(#{client := Client}, Method, Params, Timeout) ->
    ?CLIENT:request(Client, Method, iolist_to_binary(json:encode(Params)), Timeout).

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

stop_owned(#{client := _} = State) -> stop_connector(State);
stop_owned(_) -> ok.

%% One server's connection for one handle. Calls wait while it dials; a
%% client that drops is dialled again by the next call. A `check` start dials
%% once adopted to confirm the saved catalogue, and a server that says a list
%% changed is discovered again; either saves and reports a catalogue that
%% changed so the watcher can refresh the session.
link(Name, Config, Secrets, Catalogue, Start, Watcher, Owners) ->
    Wait =
        positive_ms(maps:get(<<"startupTimeoutMs">>, Config, ?DEFAULT_STARTUP_MS)) +
            positive_ms(maps:get(<<"callTimeoutMs">>, Config, ?DEFAULT_CALL_MS)),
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
                refresh => idle,
                client => none,
                waiters => [],
                dialler => none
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
            Next =
                case Start of
                    {check, _, _, _} -> dial(State, Start);
                    _ -> State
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
    State#{client => {Server, erlang:monitor(process, Pid)}, waiters => [], dialler => none}.

%% Discovers the held server again in the background; a change reported
%% meanwhile runs it once more afterwards. Dial and refresh workers are linked
%% to the trapping connector so none outlives a killed one, and monitored so a
%% worker that dies without a result still settles its attempt.
refresh(
    #{
        refresh := idle,
        client := {Server, _},
        known := {Expected, Fingerprint, Save},
        name := Name,
        watcher := Watcher
    } = State
) ->
    Self = self(),
    Attempt = make_ref(),
    {Pid, Monitor} = spawn_opt(
        fun() ->
            Found =
                case albedo_mcp_catalogue:discover(Server) of
                    {ok, Ops, Summary} when {Ops, Summary} =:= Expected -> none;
                    {ok, Ops, Summary} ->
                        Save(
                            Name, Fingerprint, albedo_mcp_catalogue:encode_catalogue({Ops, Summary})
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
    State#{refresh := {Attempt, Pid, Monitor, false}};
refresh(#{refresh := {Attempt, Pid, Monitor, _}} = State) ->
    State#{refresh := {Attempt, Pid, Monitor, true}};
refresh(State) ->
    State.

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
    State#{dialler => {Attempt, Pid, Monitor}}.

dialled(Name, Config, Secrets, {check, Expected, Fingerprint, Save}, Watcher, Owner) ->
    case connect(Name, Config, Secrets, Owner) of
        {ok, Server, Expected} ->
            {ok, Server, Expected};
        {ok, Server, Catalogue} ->
            try Save(Name, Fingerprint, albedo_mcp_catalogue:encode_catalogue(Catalogue)) of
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
        client := Client,
        waiters := Waiters,
        dialler := Dialler,
        lifetime := #{
            preparer := Preparer,
            runtime_monitor := RuntimeMonitor,
            runtime := Runtime
        }
    } = State
) ->
    ClientMonitor =
        case Client of
            {_, M} -> M;
            none -> none
        end,
    DialMonitor =
        case Dialler of
            {_, _, DM} -> DM;
            none -> none
        end,
    RefreshMonitor =
        case maps:get(refresh, State) of
            {_, _, RM, _} -> RM;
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
            case {Client, Dialler} of
                {{Server, _}, _} ->
                    Alias ! {Alias, {ok, Server}},
                    connector(State);
                {none, none} ->
                    connector(dial(State#{waiters => [Alias]}, redial));
                {none, _} ->
                    connector(State#{waiters => [Alias | Waiters]})
            end;
        {dialled, Attempt, Result} ->
            case Dialler of
                {Attempt, DiallerPid, Monitor} ->
                    Accepted = transfer_dial_client(Result),
                    DiallerPid ! {dial_accepted, Attempt},
                    erlang:demonitor(Monitor, [flush]),
                    connector(install_dial(Accepted, State));
                _ ->
                    close_dial_result(Result),
                    connector(State)
            end;
        {'DOWN', DialMonitor, process, _, _} ->
            answer_waiters(Waiters, unavailable),
            connector(State#{waiters := [], dialler := none});
        {'DOWN', ClientMonitor, process, _, _} ->
            stop_attempt(maps:get(refresh, State)),
            connector(State#{client => none, refresh := idle});
        {list_changed, Pid} ->
            case Client of
                {#{pid := Pid}, _} -> connector(refresh(State));
                _ -> connector(State)
            end;
        {refreshed, Attempt, Found} ->
            case maps:get(refresh, State) of
                {Attempt, _, Monitor, Again} ->
                    erlang:demonitor(Monitor, [flush]),
                    Next = refreshed(Found, State#{refresh := idle}),
                    connector(
                        case Again of
                            true -> refresh(Next);
                            false -> Next
                        end
                    );
                _ ->
                    connector(State)
            end;
        {'DOWN', RefreshMonitor, process, _, _} ->
            connector(State#{refresh := idle});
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
    case ?CLIENT:transfer(Client, self()) of
        {ok, nil} ->
            {ok, Server};
        {error, nil} ->
            close_client(Server),
            unavailable
    end;
transfer_dial_client(Result) ->
    Result.

install_dial({ok, Server}, State) ->
    answer_waiters(maps:get(waiters, State), {ok, Server}),
    held(State, Server);
install_dial({ok, Server, Catalogue}, State) ->
    install_dial({ok, Server}, refreshed(Catalogue, State));
install_dial(Failed, State) ->
    Answer =
        case Failed of
            {needs_sign_in, _, Reason} -> {needs_sign_in, Reason};
            _ -> unavailable
        end,
    answer_waiters(maps:get(waiters, State), Answer),
    State#{waiters := [], dialler := none}.

answer_waiters(Waiters, Answer) -> [Alias ! {Alias, Answer} || Alias <- Waiters].

close_dial_result({ok, Server}) -> close_client(Server);
close_dial_result({ok, Server, _}) -> close_client(Server);
close_dial_result(_) -> ok.

stop_connector(#{client := Client, dialler := Dialler, refresh := Refresh, waiters := Waiters}) ->
    answer_waiters(Waiters, unavailable),
    stop_attempt(Dialler),
    stop_attempt(Refresh),
    case Client of
        {Server, _} -> close_client(Server);
        none -> ok
    end,
    close_pending_dials().

stop_attempt(none) ->
    ok;
stop_attempt(idle) ->
    ok;
stop_attempt({_, Pid, Monitor, _}) ->
    stop_attempt({unused, Pid, Monitor});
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

valid_name(Name) ->
    byte_size(Name) > 0 andalso byte_size(Name) =< 64 andalso
        re:run(Name, <<"^[A-Za-z0-9][A-Za-z0-9_-]*$">>, [{capture, none}]) =:= match.

positive_ms(Value) when is_integer(Value), Value > 0, Value =< 3600000 -> Value;
positive_ms(_) -> erlang:error(invalid_timeout).

string_list(Value) when is_list(Value) ->
    true = lists:all(fun is_binary/1, Value),
    Value;
string_list(_) ->
    erlang:error(invalid_args).
optional_binary(null) -> <<>>;
optional_binary(Value) when is_binary(Value) -> Value;
optional_binary(_) -> erlang:error(invalid_value).

unavailable(Name) -> <<"MCP server '", Name/binary, "' is unavailable">>.

%% A request the server refused before running it, for want of a sign-in.
needs_sign_in(Name, Reason) ->
    <<"MCP server '", Name/binary, "' needs the user to sign in: ", Reason/binary,
        ". The request did not run; ask the user to sign in from the MCP settings.">>.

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
                    {error, unavailable(Name)}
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
        watch(Offline, Retry, [], 0, now_ms() + Retry, Lifetime)
    end).

watch(
    Offline,
    Retry,
    Reasons,
    Failures,
    Next,
    #{preparer := Preparer, runtime_monitor := RuntimeMonitor, runtime := Runtime} = Lifetime
) ->
    receive
        {'DOWN', Ref, process, _, _} when Ref =:= Preparer; Ref =:= RuntimeMonitor -> ok;
        {adopt, Runtime, Alias} ->
            Alias ! {Alias, {ok, nil}},
            watch(Offline, Retry, Reasons, Failures, Next, Lifetime);
        {adopt, _, Alias} ->
            Alias ! {Alias, {error, <<"MCP adoption caller is not its runtime">>}},
            watch(Offline, Retry, Reasons, Failures, Next, Lifetime);
        stop ->
            ok;
        {changed, Name} ->
            Reason = <<"MCP server ", Name/binary, " changed what it offers">>,
            watch(Offline, Retry, Reasons ++ [Reason], Failures, Next, Lifetime);
        {event, TurnEnded, Refresh} ->
            Ended = folded_events(TurnEnded),
            {Reasons1, Failures1, Next1} = maybe_probe(Offline, Retry, Reasons, Failures, Next),
            case Reasons1 =/= [] andalso Ended of
                true -> Refresh(hd(Reasons1));
                false -> ok
            end,
            watch(Offline, Retry, Reasons1, Failures1, Next1, Lifetime)
    end.

%% Folds the events already queued into one, so a burst costs one probe; the
%% turn counts as ended if any of them ended it.
folded_events(TurnEnded) ->
    receive
        {event, Later, _} -> folded_events(TurnEnded orelse Later)
    after 0 -> TurnEnded
    end.

maybe_probe(_, _, Reasons, Failures, Next) when Reasons =/= [] -> {Reasons, Failures, Next};
maybe_probe([], _, [], Failures, Next) ->
    {[], Failures, Next};
maybe_probe(Offline, Retry, [], Failures, Next) ->
    Now = now_ms(),
    case Now >= Next of
        false ->
            {[], Failures, Next};
        true ->
            case [Name || {Name, Config} <- Offline, probe(Name, Config)] of
                [] ->
                    Wait = min(Retry bsl Failures, Retry * ?RETRY_CEILING),
                    {[], Failures + 1, now_ms() + Wait};
                Back ->
                    {[<<"MCP server ", N/binary, " is reachable again">> || N <- Back], 0, now_ms()}
            end
    end.

now_ms() -> erlang:monotonic_time(millisecond).

%% Validate persisted transport references and secret patches without resolving
%% environment variables or starting a client.
validate_settings(Name, Server, Secret) ->
    try
        true = valid_name(Name),
        case Server of
            none ->
                ok;
            {some, Config} when is_map(Config) ->
                true = is_boolean(maps:get(<<"enabled">>, Config, true)),
                lists:foreach(
                    fun(Field) -> _ = positive_ms(maps:get(Field, Config, ?DEFAULT_CALL_MS)) end,
                    [<<"startupTimeoutMs">>, <<"callTimeoutMs">>]
                ),
                lists:foreach(
                    fun(Field) ->
                        case maps:get(Field, Config, []) of
                            null when Field =:= <<"enabledTools">> -> ok;
                            Values -> _ = string_list(Values)
                        end
                    end,
                    [<<"args">>, <<"enabledTools">>, <<"disabledTools">>]
                ),
                case maps:get(<<"type">>, Config) of
                    <<"http">> ->
                        true = url_allowed(maps:get(<<"url">>, Config));
                    <<"stdio">> ->
                        Command = maps:get(<<"command">>, Config),
                        true = is_binary(Command) andalso byte_size(Command) > 0
                end,
                lists:foreach(
                    fun(Field) ->
                        maps:foreach(
                            fun(Target, Ref) ->
                                true =
                                    case Field of
                                        <<"headers">> -> valid_header(Target);
                                        _ -> valid_env_name(Target)
                                    end,
                                case Ref of
                                    #{<<"env">> := EnvName} when map_size(Ref) =:= 1 ->
                                        true = valid_env_name(EnvName);
                                    Text when is_binary(Text) ->
                                        case Field of
                                            <<"headers">> -> false = contains_newline(Text);
                                            _ -> ok
                                        end;
                                    _ ->
                                        erlang:error(invalid_source)
                                end
                            end,
                            maps:get(Field, Config, #{})
                        )
                    end,
                    [<<"headers">>, <<"env">>]
                ),
                case maps:get(<<"bearerTokenEnvVar">>, Config, null) of
                    null -> ok;
                    RefName -> true = valid_env_name(RefName)
                end
        end,
        true = is_map(Secret),
        maps:foreach(
            fun
                (<<"bearerToken">>, null) ->
                    ok;
                (<<"oauth">>, Record) ->
                    true = is_map(Record);
                (<<"oauthClient">>, #{<<"clientId">> := Id}) ->
                    true = is_binary(Id);
                (<<"bearerToken">>, Token) when is_binary(Token) -> false = contains_newline(Token);
                (Field, null) when Field =:= <<"headers">>; Field =:= <<"env">> -> ok;
                (Field, Changes) when Field =:= <<"headers">>; Field =:= <<"env">> ->
                    maps:foreach(
                        fun(K, V) ->
                            true =
                                case Field of
                                    <<"headers">> -> valid_header(K);
                                    _ -> valid_env_name(K)
                                end,
                            true = V =:= null orelse is_binary(V),
                            case {Field, V} of
                                {<<"headers">>, Text} when is_binary(Text) ->
                                    false = contains_newline(Text);
                                _ ->
                                    ok
                            end
                        end,
                        Changes
                    )
            end,
            Secret
        ),
        {ok, nil}
    catch
        _:_ -> {error, <<"invalid MCP name, transport references, or credentials">>}
    end.
