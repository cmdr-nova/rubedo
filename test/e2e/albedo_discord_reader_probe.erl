%% Hold a discord bot's port reader so a status line is still in flight when the manager disables the bot.
-module(albedo_discord_reader_probe).
-export([hold/0, release/0]).

hold() ->
    Manager = whereis(albedo_discord_manager),
    {monitors, Monitors} = process_info(Manager, monitors),
    [Reader] = [P || {process, P} <- Monitors],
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
