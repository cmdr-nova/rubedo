%% Release operation lifetime tracking. The marker and journal are distinct
%% pre-provisioned files. Never infer clean state from process death.
-module(albedo_release_operations).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start/0, acquire/1, finish/2, with_parent/2, run/3, carried/1, spawn_tracked/2, status/0]).
-export([start_gate/2, acquire_on/3, status_on/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(PARENT, '$albedo_release_operation').
-define(CLEAN, <<"clean\n">>).
-define(DIRTY, <<"active-or-uncertain\n">>).

paths() ->
    {
        os:getenv("ALBEDO_RELEASE_OPERATIONS_FILE", ""),
        os:getenv("ALBEDO_RELEASE_OPERATIONS_STATE_FILE", "")
    }.

start() ->
    case paths() of
        {"", ""} ->
            {ok, nil};
        {Marker, Journal} ->
            case valid_paths(Marker, Journal) of
                true ->
                    case gen_server:start_link({local, ?MODULE}, ?MODULE, {Marker, Journal}, []) of
                        {ok, _} -> {ok, nil};
                        _ -> {error, <<"release operations owner unavailable">>}
                    end;
                false ->
                    {error, <<"release operation files must be distinct absolute paths">>}
            end
    end.

valid_paths(Marker, Journal) ->
    Marker =/= "" andalso Journal =/= "" andalso Marker =/= Journal andalso
        filename:pathtype(Marker) =:= absolute andalso filename:pathtype(Journal) =:= absolute.

start_gate(Marker, Journal) ->
    gen_server:start_link(?MODULE, {Marker, Journal}, []).

acquire(Kind) ->
    case paths() of
        {"", ""} -> {ok, disabled};
        _ -> acquire_on(whereis(?MODULE), Kind, get(?PARENT))
    end.

acquire_on(Pid, Kind, Parent) ->
    safe_call(Pid, {acquire, Kind, Parent}, {error, <<"release operation admission unavailable">>}).

finish(disabled, _Confirmed) ->
    nil;
finish({lease, Pid, Ref}, Confirmed) ->
    _ = safe_call(Pid, {finish, Ref, Confirmed}, failed),
    nil.

with_parent(Lease, Run) ->
    Old = get(?PARENT),
    put(?PARENT, Lease),
    try
        Run()
    after
        case Old of
            undefined -> erase(?PARENT);
            _ -> put(?PARENT, Old)
        end
    end.

carried(Run) ->
    Parent = get(?PARENT),
    fun() -> with_parent(Parent, Run) end.

run(Kind, Invoke, Reject) ->
    case acquire(Kind) of
        {error, _} ->
            Reject();
        {ok, Lease} ->
            try with_parent(Lease, Invoke) of
                {Outcome, Confirmed} ->
                    finish(Lease, Confirmed =:= true),
                    Outcome
            catch
                Class:Reason:Stack ->
                    finish(Lease, false),
                    erlang:raise(Class, Reason, Stack)
            end
    end.

spawn_tracked(Kind, Run) ->
    case acquire(Kind) of
        {ok, disabled} ->
            {ok, spawn_link(fun() -> Run() end)};
        {ok, {lease, Gate, Ref} = Lease} ->
            Worker = spawn_link(fun() ->
                receive
                    {run, Lease} ->
                        with_parent(Lease, fun() ->
                            try Run() of
                                Confirmed -> finish(Lease, Confirmed =:= true)
                            catch
                                Class:Reason:Stack ->
                                    finish(Lease, false),
                                    erlang:raise(Class, Reason, Stack)
                            end
                        end);
                    abort ->
                        ok
                after 5000 -> ok
                end
            end),
            case safe_call(Gate, {handoff, Ref, Worker}, failed) of
                ok ->
                    Worker ! {run, Lease},
                    {ok, Worker};
                _ ->
                    Worker ! abort,
                    finish(Lease, false),
                    {error, <<"release operation handoff unavailable">>}
            end;
        {error, _} = Error ->
            Error
    end.

status() ->
    case paths() of
        {"", ""} -> {false, <<"disabled">>, 0, false, false, false, []};
        _ -> status_on(whereis(?MODULE))
    end.

status_on(Pid) ->
    safe_call(Pid, status, {true, <<"unavailable">>, 0, true, false, false, []}).

safe_call(Pid, Request, Fallback) ->
    try
        gen_server:call(Pid, Request, 5000)
    catch
        exit:_ -> Fallback
    end.

init({Marker, Journal}) ->
    %% An unavailable or previously dirty journal is never reset by startup.
    Base = #{
        marker => Marker,
        journal => Journal,
        fd => undefined,
        identity => undefined,
        leases => #{},
        dirty => true,
        uncertain => true,
        durable => false
    },
    case journal_identity(Journal) of
        {ok, Identity} ->
            case file:open(Journal, [read, write, raw, binary]) of
                {ok, Fd} ->
                    Clean = file:pread(Fd, 0, 128) =:= {ok, ?CLEAN},
                    Dirty = file:pread(Fd, 0, 128) =:= {ok, ?DIRTY},
                    State = Base#{
                        fd := Fd,
                        identity := Identity,
                        dirty := not Clean,
                        uncertain := not Clean,
                        durable := Clean orelse Dirty
                    },
                    {ok, validate(State)};
                _ ->
                    {ok, Base}
            end;
        _ ->
            {ok, Base}
    end.

journal_identity(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{
            type = regular,
            links = 1,
            mode = Mode,
            inode = I,
            major_device = Dev,
            minor_device = Minor
        }} when Mode band 8#077 =:= 0 ->
            {ok, {Dev, Minor, I}};
        _ ->
            error
    end.

validate(#{durable := true, journal := Journal, identity := Identity} = State) ->
    case journal_identity(Journal) of
        {ok, Identity} ->
            Expected =
                case maps:get(dirty, State) of
                    true -> ?DIRTY;
                    false -> ?CLEAN
                end,
            case file:pread(maps:get(fd, State), 0, 128) of
                {ok, Expected} -> State;
                _ -> State#{durable := false, uncertain := true}
            end;
        _ ->
            State#{durable := false, uncertain := true}
    end;
validate(State) ->
    State.

mode(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = Size}} when Size =< 7 ->
            case file:read_file(Path) of
                {ok, <<"open\n">>} -> <<"open">>;
                {ok, <<"closed\n">>} -> <<"closed">>;
                _ -> <<"unavailable">>
            end;
        _ ->
            <<"unavailable">>
    end.

kind(<<"tool">>) -> <<"tool">>;
kind(<<"host-call">>) -> <<"host-call">>;
kind(<<"provider">>) -> <<"provider">>;
kind(<<"mcp">>) -> <<"mcp">>;
kind(<<"mcp-stream">>) -> <<"mcp-stream">>;
kind(<<"imagegen">>) -> <<"imagegen">>;
kind(<<"honcho">>) -> <<"honcho">>;
kind(<<"extension">>) -> <<"extension">>;
kind(_) -> <<"other">>.

parent_active({lease, Pid, Ref}, Leases) when Pid =:= self() ->
    maps:is_key(Ref, Leases);
parent_active(_, _) ->
    false.

admitted(<<"open">>, _, _) -> true;
admitted(<<"closed">>, Parent, Leases) -> parent_active(Parent, Leases);
admitted(_, _, _) -> false.

handle_call({acquire, Kind, Parent}, {Owner, _}, State0) ->
    State = validate(State0),
    Leases = maps:get(leases, State),
    case
        maps:get(durable, State) andalso
            admitted(mode(maps:get(marker, State)), Parent, Leases)
    of
        true ->
            case mark_dirty(State) of
                #{durable := true} = DirtyState ->
                    Ref = make_ref(),
                    Monitor = erlang:monitor(process, Owner),
                    {reply, {ok, {lease, self(), Ref}}, DirtyState#{
                        leases := Leases#{Ref => {Owner, Monitor, kind(Kind)}}
                    }};
                Failed ->
                    {reply, {error, <<"release operation journal unavailable">>}, Failed}
            end;
        false ->
            {reply, {error, <<"release operation admission closed or unavailable">>}, State}
    end;
handle_call({handoff, Ref, Worker}, {Owner, _}, #{leases := Leases} = State) ->
    case maps:find(Ref, Leases) of
        {ok, {Owner, OldMonitor, Kind}} ->
            NewMonitor = erlang:monitor(process, Worker),
            erlang:demonitor(OldMonitor, [flush]),
            {reply, ok, State#{leases := Leases#{Ref => {Worker, NewMonitor, Kind}}}};
        _ ->
            {reply, failed, State}
    end;
handle_call({finish, Ref, Confirmed}, {Owner, _}, #{leases := Leases} = State) ->
    case maps:find(Ref, Leases) of
        {ok, {Owner, Monitor, _}} ->
            erlang:demonitor(Monitor, [flush]),
            Next = State#{
                leases := maps:remove(Ref, Leases),
                uncertain := maps:get(uncertain, State) orelse Confirmed =/= true
            },
            {reply, ok, settle(Next)};
        _ ->
            {reply, failed, State}
    end;
handle_call(status, _From, State0) ->
    State = validate(State0),
    Leases = maps:get(leases, State),
    Mode = mode(maps:get(marker, State)),
    Uncertain = maps:get(uncertain, State),
    Durable = maps:get(durable, State),
    Active = maps:size(Leases),
    Drained = Mode =:= <<"closed">> andalso Active =:= 0 andalso not Uncertain andalso Durable,
    Counts = maps:fold(
        fun(_, {_, _, Kind}, Acc) ->
            maps:update_with(Kind, fun(N) -> N + 1 end, 1, Acc)
        end,
        #{},
        Leases
    ),
    {reply, {true, Mode, Active, Uncertain, Durable, Drained, lists:sort(maps:to_list(Counts))},
        State};
handle_call(_, _, State) ->
    {reply, failed, State}.

handle_cast(_, State) -> {noreply, State}.

handle_info({'DOWN', Monitor, process, _, _}, #{leases := Leases} = State) ->
    Remaining = maps:filter(fun(_, {_, M, _}) -> M =/= Monitor end, Leases),
    case map_size(Remaining) =:= map_size(Leases) of
        true -> {noreply, State};
        false -> {noreply, State#{leases := Remaining, uncertain := true}}
    end;
handle_info(_, State) ->
    {noreply, State}.

mark_dirty(#{dirty := true} = State) -> State;
mark_dirty(State) -> persist(?DIRTY, true, State).

settle(#{leases := Leases, uncertain := false, durable := true} = State) when
    map_size(Leases) =:= 0
->
    persist(?CLEAN, false, validate(State));
settle(State) ->
    validate(State).

persist(Bytes, Dirty, #{durable := true, fd := Fd} = State) ->
    case file:position(Fd, bof) of
        {ok, 0} ->
            case file:write(Fd, Bytes) of
                ok ->
                    case file:truncate(Fd) of
                        ok ->
                            case file:sync(Fd) of
                                ok -> validate(State#{dirty := Dirty});
                                _ -> failed(State)
                            end;
                        _ ->
                            failed(State)
                    end;
                _ ->
                    failed(State)
            end;
        _ ->
            failed(State)
    end;
persist(_, _, State) ->
    failed(State).

failed(State) ->
    State#{durable := false, uncertain := true}.

terminate(_, #{fd := undefined}) -> ok;
terminate(_, #{fd := Fd}) -> file:close(Fd).
code_change(_, State, _) -> {ok, State}.
