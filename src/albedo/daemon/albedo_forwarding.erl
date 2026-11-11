%% The process half of albedo/daemon/forwarding: one worker per name (a
%% daemon's pusher or collector), woken by pokes, and this machine's name.
-module(albedo_forwarding).
-export([start/2, poke/1, wait/1, hostname/0]).

%% Runs Work in a process registered as Name unless one already runs.
start(Name, Work) ->
    case global:whereis_name({?MODULE, Name}) of
        undefined ->
            _ = spawn(fun() ->
                case global:register_name({?MODULE, Name}, self()) of
                    yes -> Work();
                    no -> ok
                end
            end),
            nil;
        _ ->
            nil
    end.

%% Wakes the worker registered as Name; false when none runs.
poke(Name) ->
    case global:whereis_name({?MODULE, Name}) of
        undefined ->
            false;
        Pid ->
            Pid ! {?MODULE, poke},
            true
    end.

%% Waits up to Ms for a poke, taking every poke already queued; true when
%% one came.
wait(Ms) ->
    receive
        {?MODULE, poke} ->
            drain(),
            true
    after max(0, Ms) -> false
    end.

drain() ->
    receive
        {?MODULE, poke} -> drain()
    after 0 -> ok
    end.

hostname() ->
    {ok, Name} = inet:gethostname(),
    unicode:characters_to_binary(hd(string:split(Name, "."))).
