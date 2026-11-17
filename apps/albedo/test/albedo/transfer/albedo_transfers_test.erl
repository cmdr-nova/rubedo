%% An import's worker is one process per transfer, so a wake that lands while
%% it is still on its last step cannot be seen by E2E without holding that step.
-module(albedo_transfers_test).
-include_lib("eunit/include/eunit.hrl").

a_wake_during_the_last_step_runs_the_work_again_test() ->
    Parent = self(),
    Key = list_to_binary(integer_to_list(erlang:unique_integer([positive]))),
    Work = fun() ->
        Parent ! {step, self()},
        receive
            release -> ok
        end
    end,
    ?assert('albedo@transfer@transfer_files':run_once(Key, Work)),
    First =
        receive
            {step, Pid} -> Pid
        after 5000 -> error(no_first_step)
        end,
    %% The state a wake wrote is not read by a step already past its read.
    ?assertNot('albedo@transfer@transfer_files':run_once(Key, Work)),
    Monitor = erlang:monitor(process, First),
    First ! release,
    Second =
        receive
            {step, Again} -> Again
        after 5000 -> error(wake_lost)
        end,
    Second ! release,
    receive
        {'DOWN', Monitor, process, First, _} -> ok
    after 5000 -> error(no_exit)
    end,
    wait_unregistered(Key, 50).

wait_unregistered(_, 0) ->
    error(still_registered);
wait_unregistered(Key, N) ->
    case global:whereis_name({albedo_transfer, Key}) of
        undefined ->
            ok;
        _ ->
            timer:sleep(20),
            wait_unregistered(Key, N - 1)
    end.
