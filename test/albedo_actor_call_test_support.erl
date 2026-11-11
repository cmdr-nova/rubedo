-module(albedo_actor_call_test_support).
-export([monitor_state/0, mailbox_size/0, suspend/1, resume/1]).

monitor_state() ->
    {monitors, Monitors} = process_info(self(), monitors),
    {messages, Messages} = process_info(self(), messages),
    Downs = [Ref || {'DOWN', Ref, process, _, _} <- Messages],
    {length(Monitors), length(Downs)}.

mailbox_size() ->
    {message_queue_len, Size} = process_info(self(), message_queue_len),
    Size.

suspend(Pid) ->
    sys:suspend(Pid),
    nil.
resume(Pid) ->
    sys:resume(Pid),
    nil.
