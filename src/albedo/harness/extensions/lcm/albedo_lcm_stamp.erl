-module(albedo_lcm_stamp).
-export([stamp/1]).

%% When something happened, in the daemon machine's local time with its
%% offset and the weekday: "Sun Nov 1 2026, 8:53am UTC-5". It never says
%% "today", so a memory's header reads the same on every later request and
%% the provider's cache of it stays valid.
stamp(Ms) ->
    {{Y, Mo, D} = Date, {H, M, _}} = Local = calendar:system_time_to_local_time(Ms, millisecond),
    Utc = calendar:system_time_to_universal_time(Ms, millisecond),
    Offset =
        (calendar:datetime_to_gregorian_seconds(Local) -
            calendar:datetime_to_gregorian_seconds(Utc)) div 60,
    Day = element(
        calendar:day_of_the_week(Date), {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}
    ),
    Month = element(
        Mo, {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
    ),
    Half =
        if
            H < 12 -> "am";
            true -> "pm"
        end,
    Hour =
        case H rem 12 of
            0 -> 12;
            Twelve -> Twelve
        end,
    iolist_to_binary(
        io_lib:format(
            "~s ~s ~B ~B, ~B:~2..0B~s ~s",
            [Day, Month, D, Y, Hour, M, Half, zone(Offset)]
        )
    ).

zone(0) ->
    "UTC";
zone(Minutes) ->
    Sign =
        if
            Minutes < 0 -> "-";
            true -> "+"
        end,
    case abs(Minutes) rem 60 of
        0 -> io_lib:format("UTC~s~B", [Sign, abs(Minutes) div 60]);
        Rest -> io_lib:format("UTC~s~B:~2..0B", [Sign, abs(Minutes) div 60, Rest])
    end.
