%% Hold the ledger's reader pool open into the store's close.
-module(albedo_store_close_probe).
-export([hold_json/0]).

%% Starts one read that lasts from now until 3 s after the store's capture lane
%% closes. The store closes that lane first, then waits for this read before
%% closing the reader pool, so for those 3 s the pool is closing while the
%% daemon still runs: any read the daemon starts then meets a closing store.
hold_json() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Ledger = 'albedo@harness@runtime':ledger(Runtime),
    {store, _, _, {some, Captures}} = Ledger,
    Lane = 'albedo@harness@sdk@store@readers':owner(Captures),
    Caller = self(),
    spawn(fun() ->
        'albedo@harness@sdk@store':snapshot(Ledger, fun(_) ->
            Caller ! held,
            Closed = monitor(process, Lane),
            receive
                {'DOWN', Closed, _, _, _} -> timer:sleep(3000)
            after 60000 -> ok
            end
        end)
    end),
    receive
        held -> json:encode(#{held => true})
    after 10000 -> error(not_held)
    end.
