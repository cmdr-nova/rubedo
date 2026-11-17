%% A resource with owner monitors before readiness; composition tests need a
%% controlled allocator because the production registry cannot gate plugins.
-module(albedo_composition_ownership_test_support).
-export([start/2, adopt/1, close/1, down/1, kill/1]).

start(Preparer, Runtime) ->
    Parent = self(),
    Ref = make_ref(),
    Pid = spawn(fun() ->
        Preparation = monitor(process, Preparer),
        Host = monitor(process, Runtime),
        Parent ! {Ref, self()},
        loop(Preparation, Host, Runtime)
    end),
    receive
        {Ref, Pid} -> Pid
    after 1000 -> error(resource_start_timeout)
    end.

loop(Preparation, Host, Runtime) ->
    receive
        {'DOWN', Host, process, _, _} ->
            ok;
        {'DOWN', Preparation, process, _, _} ->
            ok;
        {adopt, Runtime, Ref} ->
            case Preparation of
                adopted -> ok;
                _ -> demonitor(Preparation, [flush])
            end,
            Runtime ! {Ref, {ok, nil}},
            loop(adopted, Host, Runtime);
        {adopt, Caller, Ref} ->
            Caller ! {Ref, {error, <<"wrong runtime">>}},
            loop(Preparation, Host, Runtime)
    end.

adopt(Pid) ->
    Ref = monitor(process, Pid),
    Pid ! {adopt, self(), Ref},
    receive
        {Ref, Reply} ->
            demonitor(Ref, [flush]),
            Reply;
        {'DOWN', Ref, process, Pid, _} ->
            {error, <<"resource ended">>}
    after 1000 ->
        demonitor(Ref, [flush]),
        {error, <<"adoption timeout">>}
    end.

close(Pid) ->
    kill(Pid),
    nil.
kill(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> nil
    after 1000 -> error(resource_close_timeout)
    end.
down(Pid) ->
    Ref = monitor(process, Pid),
    receive
        {'DOWN', Ref, process, Pid, _} -> true
    after 1000 ->
        demonitor(Ref, [flush]),
        false
    end.
