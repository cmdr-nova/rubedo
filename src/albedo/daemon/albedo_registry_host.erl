%% The runtime host the session registry serves, readable without a call to the
%% registry actor. It is published while the registry is open and withdrawn when
%% it begins to close, so a reader that finds nothing asks the actor, which
%% refuses.
-module(albedo_registry_host).
-export([publish/2, withdraw/1, find/1]).

-define(TABLE, albedo_registry_host).

publish(Registry, Host) -> albedo_registry:register(?TABLE, Registry, Host).

withdraw(Registry) -> albedo_registry:forget(?TABLE, Registry).

find(Registry) ->
    case albedo_registry:lookup(?TABLE, Registry) of
        {ok, Host} -> {ok, Host};
        undefined -> {error, nil}
    end.
