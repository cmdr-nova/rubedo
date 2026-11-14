%% Session inbox registry: session id -> the closure its actor registered to
%% hear that its inbox changed.
%%
%% Rows are stored from outside any session actor (a kernel host route, an
%% HTTP request, an extension's service), so the inbox needs a lookup from
%% session id to the actor that reads it. A missing or crashed session is not
%% an error: the row is durable, and the dispatcher loads the session.
-module(albedo_mailbox).
-export([register/2, forget/1, tell/1, registered/1, on_waiting/1, waiting/0]).

-define(TABLE, albedo_mailbox).

register(Id, Fun) -> albedo_registry:register(?TABLE, Id, Fun).

forget(Id) -> albedo_registry:forget(?TABLE, Id).

registered(Id) ->
    albedo_registry:lookup(?TABLE, Id) =/= undefined.

%% The closure only sends, so this runs on the store's writer after a commit.
%% It answers whether its actor is alive; a dead one's rows go to the
%% dispatcher.
tell(Id) ->
    case albedo_registry:call(?TABLE, Id, 0, [], false, false) of
        true -> nil;
        _ -> waiting()
    end.

%% The daemon's dispatcher: woken when a stored row has no session to read
%% it, instead of waiting for its next tick.
on_waiting(Wake) ->
    persistent_term:put({?MODULE, dispatcher}, Wake),
    nil.

waiting() ->
    case persistent_term:get({?MODULE, dispatcher}, undefined) of
        undefined ->
            nil;
        Wake ->
            Wake(),
            nil
    end.
