-module(albedo_discord_startup_test_support).
-export([run/0, exercise/0, gated_supervisor/1, gated_registration/2]).

%% Clone only the callback's module. Production modules remain loaded unchanged;
%% fault gates exist exclusively in this test copy's two external boundaries.
%% The production manager is a VM singleton. A separate VM keeps these real
%% startup faults from competing with other tests' installed extensions.
run() ->
    {ok, Peer, _} = peer:start_link(#{
        connection => standard_io,
        args => ["+S", "2:2", "-pa" | code:get_path()]
    }),
    try
        peer:call(Peer, ?MODULE, exercise, [])
    after
        peer:stop(Peer)
    end.

exercise() ->
    Source = 'albedo@harness@extensions@discord@extension',
    Copy = albedo_discord_startup_subject,
    Beam = code:which(Source),
    Path = filename:join([
        filename:dirname(filename:dirname(Beam)),
        "_gleam_artefacts",
        atom_to_list(Source) ++ ".abstr"
    ]),
    {ok, Bytes} = file:read_file(Path),
    Forms = patch(binary_to_term(Bytes), Copy),
    {ok, Copy, Binary} = compile:forms(Forms, [binary, export_all, nowarn_export_all]),
    {module, Copy} = code:load_binary(Copy, "discord-startup-test", Binary),
    Store = 'albedo@harness@sdk@store',
    {ok, Db} = Store:start(<<":memory:">>, <<>>),
    {ok, Other} = Store:start(<<":memory:">>, <<>>),
    persistent_term:put({?MODULE, controller}, self()),
    try
        persistent_term:put({?MODULE, mode}, fail),
        {error, _} = Copy:start_manager(startup(Db)),
        undefined = whereis(albedo_discord_owner),
        undefined = whereis(albedo_discord_manager),
        failed_attempt(Copy, Db, registration_error),
        failed_attempt(Copy, Db, registration_crash),
        persistent_term:put({?MODULE, mode}, gate),
        Parent = self(),
        {Caller, CallerDown} = spawn_monitor(fun() ->
            Parent ! {startup, Copy:start_manager(startup(Db))}
        end),
        Owner =
            receive
                {initializing, Pid} -> Pid
            end,
        assert_no_startup(),
        Owner ! initialize,
        receive
            {registering, Owner} -> ok
        end,
        assert_no_startup(),
        Owner ! register_cleanup,
        receive
            {startup, {ok, nil}} -> ok
        end,
        receive
            {'DOWN', CallerDown, process, Caller, normal} -> ok
        end,
        Manager = whereis(albedo_discord_manager),
        true = is_pid(Manager),
        {ok, nil} = Copy:start_manager(startup(Db)),
        Manager = whereis(albedo_discord_manager),
        {error, _} = Copy:start_manager(startup(Other)),
        Manager = whereis(albedo_discord_manager),
        %% A suspended manager cannot finish any store work. Closing must
        %% still confirm its termination before returning.
        true = erlang:suspend_process(Manager),
        {links, [Supervisor]} = process_info(Owner, links),
        SupervisorDown = monitor(process, Supervisor),
        OwnerDown = monitor(process, Owner),
        ManagerDown = monitor(process, Manager),
        Store:close(Db),
        receive
            {'DOWN', OwnerDown, process, Owner, _} -> ok
        end,
        receive
            {'DOWN', ManagerDown, process, Manager, _} -> ok
        end,
        receive
            {'DOWN', SupervisorDown, process, Supervisor, _} -> ok
        end,
        undefined = whereis(albedo_discord_owner),
        undefined = whereis(albedo_discord_manager),
        persistent_term:put({?MODULE, mode}, pass),
        {ok, nil} = Copy:start_manager(startup(Other)),
        Store:close(Other),
        nil
    after
        catch Store:close(Db),
        catch Store:close(Other),
        persistent_term:erase({?MODULE, controller}),
        persistent_term:erase({?MODULE, mode}),
        code:delete(Copy),
        code:purge(Copy)
    end.

assert_no_startup() ->
    receive
        {startup, Result} -> error({premature_startup, Result})
    after 0 -> ok
    end.

gated_supervisor(Builder) ->
    case persistent_term:get({?MODULE, mode}) of
        fail ->
            {error, {init_failed, <<"injected Discord supervisor failure">>}};
        gate ->
            persistent_term:get({?MODULE, controller}) ! {initializing, self()},
            receive
                initialize -> ok
            end,
            'gleam@otp@static_supervisor':start(Builder);
        pass ->
            'gleam@otp@static_supervisor':start(Builder);
        _ ->
            {ok, {started, Supervisor, _} = Started} =
                'gleam@otp@static_supervisor':start(Builder),
            persistent_term:get({?MODULE, controller}) !
                {failed_tree, self(), Supervisor, whereis(albedo_discord_manager)},
            {ok, Started}
    end.

gated_registration(Db, Stop) ->
    case persistent_term:get({?MODULE, mode}) of
        gate ->
            persistent_term:get({?MODULE, controller}) ! {registering, self()},
            receive
                register_cleanup -> ok
            end;
        _ ->
            ok
    end,
    case persistent_term:get({?MODULE, mode}) of
        registration_error -> {error, <<"injected registration rejection">>};
        registration_crash -> error(injected_owner_crash);
        _ -> 'albedo@harness@sdk@store':stop_before_close(Db, Stop)
    end.

failed_attempt(Copy, Db, Mode) ->
    persistent_term:put({?MODULE, mode}, Mode),
    {error, _} = Copy:start_manager(startup(Db)),
    receive
        {failed_tree, Owner, Supervisor, Manager} ->
            lists:foreach(
                fun(Pid) ->
                    Monitor = monitor(process, Pid),
                    receive
                        {'DOWN', Monitor, process, Pid, _} -> ok
                    end,
                    false = is_process_alive(Pid)
                end,
                [Owner, Supervisor, Manager]
            )
    end,
    undefined = whereis(albedo_discord_owner),
    undefined = whereis(albedo_discord_manager).

patch({attribute, Line, module, _}, Copy) ->
    {attribute, Line, module, Copy};
patch({remote, Line, {atom, A, 'gleam@otp@static_supervisor'}, {atom, B, start}}, _) ->
    {remote, Line, {atom, A, ?MODULE}, {atom, B, gated_supervisor}};
patch({remote, Line, {atom, A, 'albedo@harness@sdk@store'}, {atom, B, stop_before_close}}, _) ->
    {remote, Line, {atom, A, ?MODULE}, {atom, B, gated_registration}};
patch(Tuple, Copy) when is_tuple(Tuple) ->
    list_to_tuple([patch(Value, Copy) || Value <- tuple_to_list(Tuple)]);
patch(List, Copy) when is_list(List) -> [patch(Value, Copy) || Value <- List];
patch(Value, _) ->
    Value.

%% The extension.Startup record a StartupPlugin receives, with notifications
%% going nowhere.
startup(Db) -> {startup, Db, 'albedo@daemon@mail':inbox(), fun(_, _, _) -> nil end}.
