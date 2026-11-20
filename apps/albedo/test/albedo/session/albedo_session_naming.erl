%% Send the session the naming messages its `commands` binding sends: the
%% person's name, the model's rename, and the name read.
-module(albedo_session_naming).
-export([select/2, suggest/2, read/1]).

select(Session, Name) ->
    'gleam@otp@actor':call(Session, 5000, fun(R) -> {change_name, Name, R} end).

suggest(Session, Name) ->
    'gleam@otp@actor':call(Session, 5000, fun(R) -> {suggest_name, Name, R} end).

read(Session) ->
    'gleam@otp@actor':call(Session, 5000, fun(R) -> {read_name, R} end).
