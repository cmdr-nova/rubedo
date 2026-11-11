-module(albedo_artifacts).
-export([bridge/0, listen/1, wait/3, changed/1]).

-define(WAITS, albedo_artifact_waits).

%% The page bridge (priv/artifacts/bridge.js), read once per daemon.
bridge() ->
    case persistent_term:get({?MODULE, bridge}, undefined) of
        undefined ->
            Path =
                case albedo_code:priv_dir() of
                    {error, _} -> "priv/artifacts/bridge.js";
                    Dir -> filename:join([Dir, "artifacts", "bridge.js"])
                end,
            case file:read_file(Path) of
                {ok, Source} ->
                    persistent_term:put({?MODULE, bridge}, Source),
                    {ok, Source};
                {error, Reason} ->
                    {error, iolist_to_binary(io_lib:format("cannot read ~ts: ~p", [Path, Reason]))}
            end;
        Source ->
            {ok, Source}
    end.

%% Tabs on `latest/` waiting for an artifact's next version, keyed by
%% {Artifact, Ref}. A waiter registers before it reads the version, so a save
%% lands either in that read or in a wake.
listen(Id) ->
    Ref = make_ref(),
    albedo_registry:register(?WAITS, {Id, Ref}, self()),
    Ref.

wait(Id, Ref, Timeout) ->
    receive
        {?MODULE, Ref} -> ok
    after Timeout -> ok
    end,
    albedo_registry:forget(?WAITS, {Id, Ref}),
    %% A wake sent between the timeout and the forget.
    receive
        {?MODULE, Ref} -> ok
    after 0 -> ok
    end,
    nil.

%% Wakes every waiter on an artifact once, taking them off the table, so a
%% waiter killed mid-wait is not kept past the next change.
changed(Id) ->
    Waiting =
        try
            ets:match(?WAITS, {{Id, '$1'}, '$2'})
        catch
            error:badarg -> []
        end,
    lists:foreach(
        fun([Ref, Pid]) ->
            albedo_registry:forget(?WAITS, {Id, Ref}),
            Pid ! {?MODULE, Ref}
        end,
        Waiting
    ),
    nil.
