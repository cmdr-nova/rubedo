-module(albedo_actor_call).
-export([with_reply/2]).

%% The monitor doubles as a reply address. Retiring it drops later replies;
%% anything delivered before retirement must also leave the caller's mailbox.
with_reply(Callee, Run) ->
    Alias = erlang:monitor(process, Callee, [{alias, demonitor}]),
    try Run({subject, Alias, Alias}, Alias)
    after
        erlang:demonitor(Alias, [flush]),
        flush(Alias)
    end.

flush(Alias) ->
    receive {Alias, _} -> flush(Alias)
    after 0 -> ok
    end.
