-module(albedo_clock).
-export([delay/1, send_after/3]).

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
