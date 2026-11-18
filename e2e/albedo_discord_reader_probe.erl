%% Hold a discord bot's port reader so a status line is still in flight when the manager disables the bot.
-module(albedo_discord_reader_probe).
-export([hold/1, release/0]).

hold(Bot) ->
    %% The manager's name is made fresh at startup, so the daemon finds it only
    %% through its handle. A probe finds it by the name's prefix instead.
    [Manager] = [
        whereis(Name)
     || Name <- registered(),
        lists:prefix("albedo_discord_manager$", atom_to_list(Name))
    ],
    %% Select this bot's reader from its owner, independently of transient
    %% monitors the manager holds during store and actor calls.
    {state, _Store, _Inbox, _Invalidate, _Enabled, _Subject, Bots, _ManagerGeneration} = sys:get_state(
        Manager
    ),
    {live, _Token, _Route, {some, Helper}, _Generation, _Status, _Failures, _RetryAt, _Fatal} = maps:get(
        Bot, Bots
    ),
    Reader = 'albedo_sdk@helper_port':pid(Helper),
    Parent = self(),
    Holder = spawn(fun() ->
        true = erlang:suspend_process(Reader),
        Parent ! held,
        receive
            release -> ok
        end
    end),
    register(albedo_discord_reader_holder, Holder),
    receive
        held -> <<"held">>
    after 5000 -> error(not_held)
    end.

release() ->
    albedo_discord_reader_holder ! release,
    <<"released">>.
