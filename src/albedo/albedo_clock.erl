-module(albedo_clock).
-export([delay/1, send_after/3, local_parts/1, utc_parts/1, parse_rfc3339/1]).

%% A timer's delay, divided by ALBEDO_TEST_TIME_SCALE when a test daemon sets it
%% (robot-docs/runtime.md). The scale is read once per VM.
delay(Milliseconds) when Milliseconds =< 0 -> Milliseconds;
delay(Milliseconds) ->
    case scale() of
        1 -> Milliseconds;
        Scale -> max(1, Milliseconds div Scale)
    end.

send_after(Milliseconds, Destination, Message) ->
    erlang:send_after(delay(Milliseconds), Destination, Message).

scale() ->
    case persistent_term:get({?MODULE, scale}, undefined) of
        undefined ->
            Scale =
                case string:to_integer(os:getenv("ALBEDO_TEST_TIME_SCALE", "")) of
                    {Value, []} when Value > 1 -> Value;
                    _ -> 1
                end,
            persistent_term:put({?MODULE, scale}, Scale),
            Scale;
        Scale ->
            Scale
    end.

local_parts(Ms) ->
    {Date, Time} = Local = calendar:system_time_to_local_time(Ms, millisecond),
    Utc = calendar:system_time_to_universal_time(Ms, millisecond),
    Offset =
        (calendar:datetime_to_gregorian_seconds(Local) -
            calendar:datetime_to_gregorian_seconds(Utc)) div 60,
    {local_parts, Date, Time, calendar:day_of_the_week(Date), Offset}.

utc_parts(Seconds) -> calendar:system_time_to_universal_time(Seconds, second).

parse_rfc3339(Text) ->
    try
        Ms = calendar:rfc3339_to_system_time(binary_to_list(Text), [{unit, millisecond}]),
        {ok, Ms}
    catch
        _:_ -> {error, nil}
    end.
