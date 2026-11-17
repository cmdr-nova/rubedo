%% Exact exception classification cannot be asserted through HTTP: application
%% panics and disappearing actor handles must have different failure behavior.
-module(albedo_daemon_request_test).
-include_lib("eunit/include/eunit.hrl").

closed_actor_calls_are_unavailable_test() ->
    lists:foreach(
        fun(Message) ->
            Reason = #{
                module => <<"gleam/erlang/process">>,
                function => <<"perform_call">>,
                message => Message
            },
            ?assertMatch(
                {error, Message},
                'albedo@daemon@request_guard':http_request(fun() ->
                    erlang:error(Reason)
                end)
            )
        end,
        [
            <<"callee exited: ProcessDown(..., Normal)">>,
            <<"Callee subject had no owner">>,
            <<"callee did not send reply before timeout">>
        ]
    ).

closed_calls_name_albedos_frames_test() ->
    Message = <<"Callee subject had no owner">>,
    Reason = #{
        module => <<"gleam/erlang/process">>,
        function => <<"perform_call">>,
        message => Message
    },
    Stack = [
        {'gleam@erlang@process', perform_call, 3, []},
        {'albedo_sdk@store', write, 2, []},
        {'albedo_protect', rescue, 1, []},
        {'albedo@daemon@session', run, 1, []},
        {'albedo_ext_demo@feature', go, 1, []},
        {'albedo@daemon@request_guard', http_request, 1, []},
        {?MODULE, caller, 0, []}
    ],
    ?assertEqual(
        {error,
            <<Message/binary,
                " in albedo_sdk@store:write < albedo@daemon@session:run"
                " < albedo_ext_demo@feature:go">>},
        'albedo@daemon@request_guard':http_request(fun() ->
            erlang:raise(error, Reason, Stack)
        end)
    ).

unrelated_errors_keep_their_reason_test() ->
    Reasons = [
        #{
            module => <<"application">>,
            function => <<"perform_call">>,
            message => <<"callee exited: unrelated application error">>
        },
        #{
            module => <<"gleam/erlang/process">>,
            function => <<"perform_call">>,
            message => <<"callee did not send reply before timeout: application error">>
        },
        #{
            module => <<"gleam/erlang/process">>,
            function => <<"application_call">>,
            message => <<"callee did not send reply before timeout">>
        },
        application_bug
    ],
    lists:foreach(
        fun(Reason) ->
            ?assertException(
                error,
                Reason,
                'albedo@daemon@request_guard':http_request(fun() ->
                    erlang:error(Reason)
                end)
            )
        end,
        Reasons
    ),
    ?assertException(
        throw,
        application_bug,
        'albedo@daemon@request_guard':http_request(fun() ->
            throw(application_bug)
        end)
    ).

ordinary_responses_pass_through_test() ->
    ?assertEqual({ok, response}, 'albedo@daemon@request_guard':http_request(fun() -> response end)).
