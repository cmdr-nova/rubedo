%% Measurements run in the existing runtime process. No tracing copies runtime
%% state into another mailbox. Only compact timestamps survive each sample.
-module(albedo_runtime_measurement).
-include_lib("albedo/include/albedo@harness@runtime@state_State.hrl").
-export([sample/1, started/2, finished/2]).

path() ->
    case get({?MODULE, path}) of
        undefined ->
            Path = os:getenv("ALBEDO_ADMISSION_MEASURE"),
            put({?MODULE, path}, Path),
            Path;
        Path ->
            Path
    end.

sample(State) ->
    case path() of
        false ->
            nil;
        Path ->
            Now = erlang:monotonic_time(microsecond),
            Previous = times(),
            Pending = maps:from_list([
                {key(Request), maps:get(key(Request), Previous, Now)}
             || Request <- State#state.waiting
            ]),
            put({?MODULE, queued}, Pending),
            {message_queue_len, Mailbox} = process_info(self(), message_queue_len),
            {memory, Memory} = process_info(self(), memory),
            Ages = [Now - Since || Since <- maps:values(Pending)],
            emit(Path, #{
                event => sample,
                time_us => Now,
                queued => length(State#state.waiting),
                deferred => lists:sum([length(V) || V <- maps:values(State#state.deferred)]),
                command_waiters => lists:sum([length(V) || V <- maps:values(State#state.commands)]),
                open_waiters => lists:sum([
                    length(element(3, V))
                 || V <- maps:values(State#state.booting)
                ]),
                active => map_size(State#state.working),
                mailbox => Mailbox,
                oldest_us => lists:max([0 | Ages]),
                process_bytes => Memory,
                queued_bytes => erlang:external_size(State#state.waiting),
                max_request_bytes => lists:max([
                    0 | [erlang:external_size(R) || R <- State#state.waiting]
                ]),
                reservations => albedo_runtime_admission:stats(State#state.admission)
            }),
            nil
    end.

started(Ticket, Request) ->
    case path() of
        false ->
            nil;
        Path ->
            Now = erlang:monotonic_time(microsecond),
            Class = class(Request),
            put({?MODULE, Ticket}, {Now, Class, Now - maps:get(key(Request), times(), Now)}),
            emit(Path, #{
                event => started,
                ticket => ticket_id(Ticket),
                class => Class,
                time_us => Now,
                wait_us => Now - maps:get(key(Request), times(), Now)
            }),
            nil
    end.

finished(Ticket, Outcome) ->
    case erase({?MODULE, Ticket}) of
        undefined ->
            nil;
        {Since, Class, Wait} ->
            Now = erlang:monotonic_time(microsecond),
            emit(path(), #{
                event => finished,
                ticket => ticket_id(Ticket),
                class => Class,
                outcome => Outcome,
                time_us => Now,
                service_us => Now - Since,
                queue_and_service_us => Wait + Now - Since
            }),
            nil
    end.

times() ->
    case get({?MODULE, queued}) of
        undefined -> #{};
        Times -> Times
    end.

%% Queue identity keeps only references and compact reply addresses.
key({compose, _, _, Generation}) ->
    {compose, Generation};
key({observe, _, _, Reply, Retries, _}) ->
    {observe, Reply, Retries};
key(Request) ->
    case element(1, Request) of
        warm_spare -> {warm_spare, element(2, Request)};
        stop_spare -> {stop_spare, element(2, Request)};
        Kind -> {Kind, element(3, Request)}
    end.
class({stop_kernel, _, _, _}) -> stop;
class({observe, _, _, _, _, _}) -> observation;
class({warm_spare, _}) -> warmup;
class({stop_spare, _, _}) -> spare_stop;
class(_) -> preparation.

emit(Path, Event) ->
    _ = file:write_file(Path, [json:encode(Event), $\n], [append]),
    ok.

ticket_id(Ticket) -> iolist_to_binary(io_lib:format("~p", [Ticket])).
