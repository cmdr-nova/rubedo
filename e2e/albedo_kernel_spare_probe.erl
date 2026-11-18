%% Exercise spare kernels through the real kernel/link stack.
-module(albedo_kernel_spare_probe).
-export([stop_json/0, replace_json/1, stop_failure_json/2]).

replace_json(Id) ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@session@registry':host('gleam@erlang@process':named_subject(Name)),
    Ledger = 'albedo@runtime':ledger(Runtime),
    {some, Record} = 'albedo@kernel@link':find(Ledger, Id),
    Replacement = setelement(3, Record, <<"replacement">>),
    {ok, nil} = 'albedo@kernel@link':create(Ledger, Replacement),
    json:encode(#{replaced => true}).

%% A spare that cannot be stopped fails the open, and the kernel the open
%% booted instead must not outlive that failure.
stop_failure_json(Id, Cwd) ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@session@registry':host('gleam@erlang@process':named_subject(Name)),
    Ledger = 'albedo@runtime':ledger(Runtime),
    Host = fun(_, _) -> <<"{\"ok\":true,\"value\":null}">> end,
    Before = kernel_owners(),
    Watcher = spawn_link(fun() -> watch_owners(Before, []) end),
    Stuck = spawn(fun() -> stuck_spare() end),
    Handle = {spare, Stuck, atomics:new(1, []), #{}, fun(_) -> {error, <<"stuck">>} end},
    Opened = 'albedo@kernel':open_with_spare(
        Ledger, Id, Cwd, Host, [<<"run">>], {some, Handle}
    ),
    Watcher ! {done, self()},
    Booted =
        receive
            {seen, Seen} -> Seen
        after 5000 -> error(watcher_silent)
        end,
    Survivors = await_ended(Booted, erlang:monotonic_time(millisecond) + 5000),
    [
        try
            'albedo@kernel@driver':stop(Kernel)
        catch
            _:_ -> ok
        end
     || Kernel <- Survivors
    ],
    json:encode(#{
        failed => element(1, Opened) =:= error,
        booted => length(Booted),
        outlived => length(Survivors)
    }).

%% Refuses to be adopted and cannot be stopped. It speaks spare.Call: each
%% call carries the subject {subject, Pid, Tag} its answer goes to.
stuck_spare() ->
    receive
        {albedo_spare, {adopt, {subject, Pid, Tag}, _}} ->
            Pid ! {Tag, missing},
            stuck_spare();
        {albedo_spare, {stop, {subject, Pid, Tag}}} ->
            Pid ! {Tag, {error, <<"stuck">>}},
            stuck_spare()
    end.

%% Kernels that appeared, even if the open has stopped them again.
watch_owners(Before, Seen) ->
    Now = lists:usort(Seen ++ (kernel_owners() -- Before)),
    receive
        {done, Parent} -> Parent ! {seen, Now}
    after 5 -> watch_owners(Before, Now)
    end.

kernel_owners() ->
    [
        P
     || P <- processes(),
        case proc_lib:get_label(P) of
            {albedo_kernel, _} -> true;
            _ -> false
        end
    ].

await_ended(Kernels, Deadline) ->
    case [K || K <- Kernels, is_process_alive(K)] of
        [] ->
            [];
        Alive ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> Alive;
                false -> receive
                    after 20 -> await_ended(Kernels, Deadline)
                    end
            end
    end.

stop_json() ->
    Owner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {ok, Spare} = 'albedo@kernel@driver':start_spare(Owner, [<<"run">>]),
    {ok, nil} = 'albedo@kernel@driver':stop_spare(Spare),
    false = 'albedo@kernel@driver':spare_current(Spare),
    {ok, Spare2} = 'albedo@kernel@driver':start_spare(Owner, [<<"run">>]),
    Owner ! stop,
    Wait = fun
        Again(0) ->
            error(spare_outlived_owner);
        Again(N) ->
            case 'albedo@kernel@driver':spare_current(Spare2) of
                false -> ok;
                true -> receive
                    after 10 -> Again(N - 1)
                    end
            end
    end,
    Wait(500),
    json:encode(#{stopped => true}).
