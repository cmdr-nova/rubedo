-module(albedo_turn_lifecycle_test_support).
-export([queue_length/1]).

%% How many messages wait in `Pid`'s mailbox: a suspended runtime keeps the
%% requests sent to it, so this is the barrier that one arrived.
queue_length(Pid) ->
    {message_queue_len, Length} = erlang:process_info(Pid, message_queue_len),
    Length.
