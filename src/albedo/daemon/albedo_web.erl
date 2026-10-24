-module(albedo_web).
-behaviour(gen_server).
-export([start/1, reconcile/1, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% The daemon owns the port; the child also watches stdin for VM termination.
start(Home) ->
    {ok, _} = gen_server:start_link({local, ?MODULE}, ?MODULE, {self(), Home}, []),
    nil.

stop() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> try gen_server:stop(Pid, normal, 6000) catch exit:_ -> ok end
    end.

reconcile(Home) ->
    gen_server:cast(?MODULE, {reconcile, Home}),
    nil.

init({Owner, Home}) ->
    process_flag(trap_exit, true),
    self() ! reconcile,
    {ok, #{owner => Owner, home => Home, desired => undefined,
        child => undefined, timer => undefined, pause => 250, sequence => 0,
        output => <<>>, child_pid => 0, failure => undefined, failures => 0, blocked => false}}.

handle_call(_, _, State) -> {reply, nil, State}.

handle_cast({reconcile, Home}, #{home := Home} = State) ->
    cancel_timer(maps:get(timer, State)),
    Ready = State#{timer => undefined, blocked => false, failures => 0},
    {noreply, apply_saved(publish(Ready, <<>>))};
handle_cast(_, State) -> {noreply, State}.

handle_info(reconcile, State) -> {noreply, apply_saved(State)};
handle_info({retry, Token}, #{timer := {_, Token}} = State) ->
    {noreply, apply_saved(State#{timer => undefined})};
handle_info({Port, {data, Data}}, #{child := {Port, _}} = State) ->
    Combined = <<(maps:get(output, State))/binary, Data/binary>>,
    Size = byte_size(Combined),
    Output = binary:copy(binary:part(Combined, max(0, Size - 4096), min(Size, 4096))),
    {noreply, State#{output => Output}};
handle_info({Port, {exit_status, Status}}, #{child := {Port, Began}} = State) ->
    Fresh = case 'albedo@clock':monotonic_ms() - Began >= 30000 of
        true -> State#{pause => 250, failures => 0};
        false -> State
    end,
    Output = maps:get(output, State),
    Text = case unicode:characters_to_binary(Output) of
        Valid when is_binary(Valid) -> Valid;
        _ -> <<"base64: ", (base64:encode(Output))/binary>>
    end,
    Reason = unicode:characters_to_binary(io_lib:format("web child exited (~p): ~ts", [Status, Text])),
    {noreply, failed(Fresh#{child => undefined}, Reason, false)};
handle_info({'EXIT', Owner, Reason}, #{owner := Owner} = State) ->
    {stop, Reason, State};
handle_info(_, State) -> {noreply, State}.

apply_saved(#{home := Home, desired := Prior} = State) ->
    case saved(Home) of
        {ok, Desired} ->
            Next = case Desired =:= Prior of
                true -> State;
                false ->
                    stop_child(maps:get(child, State)),
                    cancel_timer(maps:get(timer, State)),
                    State#{desired => Desired, child => undefined,
                        timer => undefined, pause => 250, blocked => false, failures => 0}
            end,
            ensure_child(Next);
        error -> retry(State)
    end.

saved(Home) ->
    case albedo_settings_http:observe(Home, <<"ui">>, []) of
        {ok, {group_snapshot, JSON, _}} ->
            UI = json:decode(JSON),
            {ok, {maps:get(<<"web_enabled">>, UI), maps:get(<<"web_port">>, UI),
                maps:get(<<"web_local">>, UI), maps:get(<<"web_allow">>, UI)}};
        {error, _} ->
            logger:warning("cannot read saved web settings; retrying"),
            error
    end.

ensure_child(#{desired := {false, _, _, _}} = State) -> publish(State, <<>>);
ensure_child(#{blocked := true} = State) -> State;
ensure_child(#{child := undefined, timer := undefined} = State) ->
    case os:getenv("ALBEDO_CLI") of
        Missing when Missing =:= false; Missing =:= "" ->
            failed(State, <<"ALBEDO_CLI is not set; restart the daemon through the current albedo CLI">>, true);
        CLI ->
            try open_port({spawn_executable, CLI}, [binary, exit_status, use_stdio,
                stderr_to_stdout, {args, ["web", "--serve", "--no-open"]},
                {env, [{"ALBEDO_HOME", binary_to_list(maps:get(home, State))},
                    {"ALBEDO_PARENT_PID", os:getpid()}]}]) of
                Port ->
                    Pid = case erlang:port_info(Port, os_pid) of
                        {os_pid, Value} -> Value;
                        undefined -> 0
                    end,
                    publish(State#{child => {Port, 'albedo@clock':monotonic_ms()}, child_pid => Pid, output => <<>>}, <<>>)
            catch error:Reason ->
                Detail = iolist_to_binary(io_lib:format("cannot launch web child: ~p", [Reason])),
                failed(State, Detail, false)
            end
    end;
ensure_child(State) -> State.

failed(State, Reason, Stop) ->
    Same = maps:get(failure, State) =:= Reason,
    Count = case Same of true -> maps:get(failures, State) + 1; false -> 1 end,
    Blocked = Stop orelse Count >= 3,
    case {Same, Blocked} of
        {false, _} -> logger:warning("web client: ~ts", [Reason]);
        {true, true} when not Stop -> logger:warning("web client paused after repeated failures; retry with albedo web");
        _ -> ok
    end,
    Next = publish(State#{failure => Reason, failures => Count, blocked => Blocked}, Reason),
    case Blocked of true -> Next; false -> retry(Next) end.

publish(#{home := Home, sequence := Sequence} = State, Error) ->
    Next = Sequence + 1,
    Configuration = case maps:get(desired, State) of
        {_, Port, Local, Allow} -> #{<<"port">> => Port, <<"local">> => Local, <<"allow">> => Allow};
        undefined -> #{}
    end,
    Record = Configuration#{<<"daemon_pid">> => list_to_integer(os:getpid()), <<"sequence">> => Next,
        <<"error">> => Error, <<"paused">> => maps:get(blocked, State), <<"child_pid">> => maps:get(child_pid, State)},
    Path = filename:join(Home, <<"web-status.json">>),
    case albedo_credentials:write(Path, Record) of
        ok -> ok;
        {error, Reason} -> logger:warning("cannot publish web status: ~p", [Reason])
    end,
    State#{sequence => Next}.

retry(#{timer := undefined, pause := Pause} = State) ->
    Token = make_ref(),
    Timer = erlang:send_after(Pause, self(), {retry, Token}),
    State#{timer => {Timer, Token}, pause => min(Pause * 2, 10000)};
retry(State) -> State.

cancel_timer(undefined) -> ok;
cancel_timer({Timer, _}) -> erlang:cancel_timer(Timer), ok.

stop_child(undefined) -> ok;
stop_child({Port, _}) ->
    case erlang:port_info(Port, os_pid) of
        undefined -> ok;
        {os_pid, Pid} ->
            signal(Pid, "-TERM"),
            receive {Port, {exit_status, _}} -> ok
            after 2000 ->
                signal(Pid, "-KILL"),
                receive {Port, {exit_status, _}} -> ok after 2000 -> ok end
            end
    end,
    try erlang:port_close(Port) catch error:badarg -> ok end,
    ok.

signal(Pid, Signal) ->
    case os:find_executable("kill") of
        false -> logger:error("cannot stop web client: kill is not on PATH");
        Kill -> signal(Pid, Signal, Kill)
    end.

signal(Pid, Signal, Executable) ->
    try open_port({spawn_executable, Executable}, [exit_status,
        {args, [Signal, integer_to_list(Pid)]}]) of
        Kill -> receive {Kill, {exit_status, _}} -> ok after 1000 ->
            try erlang:port_close(Kill) catch error:badarg -> ok end, ok
        end
    catch error:_ -> ok
    end.

terminate(_, State) -> stop_child(maps:get(child, State)), ok.
