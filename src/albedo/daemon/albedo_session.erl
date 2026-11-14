-module(albedo_session).
-export([
    kill/1,
    discard/1,
    collect/0,
    collect_over/1,
    activity/2,
    quiet/2,
    decode_submission/1,
    submission_row/1,
    new_generation/0,
    wake_run/1,
    open_run/2
]).
kill(Pid) ->
    exit(Pid, kill),
    nil.
%% Monotonic: idle time must not move when the wall clock does.
%% The saved job book (`.jobs.json`, robot-docs/kernel.md) goes with its state.
discard(Path) ->
    file:delete(Path),
    file:delete(<<Path/binary, ".jobs.json">>),
    nil.
collect() ->
    erlang:garbage_collect(),
    nil.
%% Collects only when the heap has grown past Words, so a steady stream of small
%% messages never pays for a collection.
collect_over(Words) ->
    case erlang:process_info(self(), total_heap_size) of
        {total_heap_size, Size} when Size > Words ->
            erlang:garbage_collect(),
            nil;
        _ ->
            nil
    end.

%% One timer follows a burst; messages only mark it dirty, never add timers.
activity(Subject, Message) ->
    put(albedo_session_dirty, true),
    case get(albedo_session_collecting) of
        true ->
            nil;
        _ ->
            put(albedo_session_collecting, true),
            later(Subject, Message)
    end.

quiet(Subject, Message) ->
    case erase(albedo_session_dirty) of
        true ->
            later(Subject, Message);
        _ ->
            erase(albedo_session_collecting),
            erlang:hibernate(),
            nil
    end.

later({subject, Pid, Tag}, Message) ->
    albedo_clock:send_after(100, Pid, {Tag, Message}),
    nil.

%% Submissions saved before title text or attached files lack those fields.
decode_submission(Payload) ->
    case safe_term(Payload) of
        Old when tuple_size(Old) =:= 8, element(1, Old) =:= submission ->
            erlang:append_element(erlang:append_element(Old, none), []);
        Old when tuple_size(Old) =:= 9, element(1, Old) =:= submission ->
            erlang:append_element(Old, []);
        Current ->
            Current
    end.

%% A safe decode refuses an atom nobody created yet, and a submission's
%% constructors exist only once the modules defining them are loaded: early in
%% startup (a storage migration) they may not be.
safe_term(Payload) ->
    try
        binary_to_term(Payload, [safe])
    catch
        error:badarg ->
            lists:foreach(
                fun code:ensure_loaded/1,
                [
                    'albedo@daemon@turn',
                    'albedo@openai_api@types',
                    'albedo@harness@sdk@letter',
                    'albedo@daemon@operations'
                ]
            ),
            binary_to_term(Payload, [safe])
    end.

%% A saved submission's display text and the inbox kind it is stored as.
submission_row(Payload) ->
    Submission = decode_submission(Payload),
    Kind =
        case element(5, Submission) of
            acp -> <<"acp">>;
            continue -> <<"continue">>;
            {mail, _, task} -> <<"task">>;
            _ -> <<"chat">>
        end,
    {element(2, Submission), Kind}.

new_generation() ->
    base64:encode(crypto:strong_rand_bytes(16), #{mode => urlsafe, padding => false}).

%% Tells a run's worker its cancel latch went up, so a worker waiting on its
%% provider wakes for it instead of polling the latch.
wake_run(Pid) ->
    Pid ! {albedo_run_stop},
    nil.

%% Lets a turn's worker past its start once the turn's inputs are committed.
open_run(Pid, Upper) ->
    Pid ! {albedo_run_open, Upper},
    nil.
