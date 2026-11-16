%% What the actor_call and memo tests read of a process that Gleam does not
%% expose: monitors, mailbox length, suspension, and the memo owner's state.
-module(albedo_process_test_ffi).
-export([
    monitor_state/0,
    mailbox_size/0,
    suspend/1,
    resume/1,
    memo_swept/1,
    memo_reclaimed/1
]).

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

%% memo's owner is a Gleam actor named albedo_process_memo. Its messages
%% arrive as {Name, Message}, and its state is {state, Namespaces, Writes}.
memo_swept(Namespace) ->
    albedo_process_memo ! {albedo_process_memo, sweep},
    not maps:is_key(Namespace, memo_namespaces()).

memo_namespaces() ->
    {state, Namespaces, _} = sys:get_state(albedo_process_memo),
    Namespaces.

memo_reclaimed(Namespace) ->
    await_reclaimed(Namespace, erlang:monotonic_time(millisecond) + 5000).

await_reclaimed(Namespace, Deadline) ->
    case maps:is_key(Namespace, memo_namespaces()) of
        false ->
            true;
        true ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    await_reclaimed(Namespace, Deadline);
                false ->
                    false
            end
    end.
