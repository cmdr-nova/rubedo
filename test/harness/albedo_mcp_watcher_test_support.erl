-module(albedo_mcp_watcher_test_support).
-export([mailbox_and_owner_death/0]).
-define(NATIVE, albedo_mcp_watcher_copy).

%% Expose the real native receive boundary without adding production exports.
mailbox_and_owner_death() ->
    {ok, Forms} = epp:parse_file("src/albedo/harness/extensions/mcp/albedo_mcp.erl", [], []),
    Renamed = [
        case Form of
            {attribute, Line, module, _} -> {attribute, Line, module, ?NATIVE};
            _ -> Form
        end
     || Form <- Forms
    ],
    {ok, ?NATIVE, Code} = compile:forms(Renamed, [binary, export_all, nowarn_export_all]),
    {module, ?NATIVE} = code:load_binary(?NATIVE, "mcp-watcher-test", Code),
    Controller = self(),
    Runtime = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {Watcher, Monitor} = spawn_monitor(fun() ->
        RuntimeMonitor = monitor(process, Runtime),
        Controller ! {ready, self()},
        receive
            run -> ok
        end,
        ?NATIVE:watch_events([], 'albedo@harness@extensions@mcp@watcher':new(100, 0), #{
            preparer => none, runtime => Runtime, runtime_monitor => RuntimeMonitor
        })
    end),
    try
        receive
            {ready, Watcher} -> ok
        after 5000 -> error(no_ready)
        end,
        Watcher ! {changed, <<"a">>},
        Watcher ! {event, false, fun(Reason) -> Controller ! {refreshed, Reason} end},
        Watcher ! {event, true, fun(_) -> Controller ! wrong_callback end},
        Watcher ! {event, false, fun(_) -> Controller ! wrong_callback end},
        Watcher ! run,
        receive
            {refreshed, <<"MCP server a changed what it offers">>} -> ok
        after 5000 -> error(turn_end_lost)
        end,
        %% Same-sender adoption reply is a barrier after all queued activity.
        Watcher ! {adopt, Runtime, self()},
        receive
            {_, {ok, nil}} -> ok
        after 5000 -> error(no_barrier)
        end,
        receive
            wrong_callback -> error(callback_not_coalesced)
        after 0 -> ok
        end,
        exit(Runtime, kill),
        receive
            {'DOWN', Monitor, process, Watcher, normal} -> true
        after 5000 -> error(watcher_survived_runtime)
        end
    after
        exit(Watcher, kill),
        exit(Runtime, kill),
        demonitor(Monitor, [flush]),
        code:purge(?NATIVE),
        code:delete(?NATIVE)
    end.
