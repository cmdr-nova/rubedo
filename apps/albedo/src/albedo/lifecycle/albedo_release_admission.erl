%% A transport admission barrier, not a daemon-wide quiescence certificate.
%% The operator owns the state file; only the exact bytes "open\n" admit work.
-module(albedo_release_admission).
-behaviour(gen_server).
-export([start/1, admit/3, status/1, background_permitted/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start(<<>>) ->
    disabled;
start(Path) ->
    {ok, Pid} = gen_server:start_link(?MODULE, Path, []),
    Pid.

admit(disabled, Run, _Reject) ->
    Run();
admit(Pid, Run, Reject) ->
    case call(Pid, enter, closed) of
        {accepted, Lease} ->
            try Run() of
                Reply ->
                    call(Pid, {leave, Lease, true}, failed),
                    Reply
            catch
                Class:Reason:Stack ->
                    call(Pid, {leave, Lease, false}, failed),
                    erlang:raise(Class, Reason, Stack)
            end;
        closed ->
            Reject()
    end.

%% enabled, accepting, admitted HTTP handlers, uncertain handler outcome
status(disabled) -> {false, true, 0, false};
status(Pid) -> call(Pid, status, {true, false, 0, true}).

call(Pid, Request, Fallback) ->
    try
        gen_server:call(Pid, Request, 5000)
    catch
        exit:_ -> Fallback
    end.

init(Path) -> {ok, {Path, #{}, false}}.

handle_call(enter, {Owner, _}, {Path, Leases, Uncertain} = State) ->
    case not Uncertain andalso is_open(Path) of
        true ->
            Lease = erlang:monitor(process, Owner),
            {reply, {accepted, Lease}, {Path, Leases#{Lease => Owner}, Uncertain}};
        false ->
            {reply, closed, State}
    end;
handle_call({leave, Lease, Success}, {Owner, _}, {Path, Leases, Uncertain} = State) ->
    case maps:find(Lease, Leases) of
        {ok, Owner} ->
            erlang:demonitor(Lease, [flush]),
            {reply, ok, {Path, maps:remove(Lease, Leases), Uncertain orelse not Success}};
        _ ->
            {reply, failed, State}
    end;
handle_call(status, _From, {Path, Leases, Uncertain} = State) ->
    {reply, {true, not Uncertain andalso is_open(Path), maps:size(Leases), Uncertain}, State}.

handle_cast(_Message, State) -> {noreply, State}.

handle_info({'DOWN', Lease, process, _Owner, _Reason}, {Path, Leases, Uncertain}) ->
    case maps:is_key(Lease, Leases) of
        true -> {noreply, {Path, maps:remove(Lease, Leases), true}};
        false -> {noreply, {Path, Leases, Uncertain}}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_Version, State, _Extra) -> {ok, State}.

is_open(Path) -> file:read_file(Path) =:= {ok, <<"open\n">>}.

%% The registry serializes dispatch decisions against this operator state.
background_permitted(<<>>) -> true;
background_permitted(Path) -> is_open(Path).
