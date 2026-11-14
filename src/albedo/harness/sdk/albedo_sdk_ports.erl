%% Ports the host serves to the SDK: one Gleam record of callbacks per name,
%% put once before extensions are installed and read on every call. Serving
%% the same record again changes nothing, so a second runtime in one VM (a
%% test) does not disturb the first.
-module(albedo_sdk_ports).
-export([serve/2, served/1]).

serve(Name, Port) ->
    persistent_term:put({?MODULE, Name}, Port),
    nil.

%% {ok, Port}, or {error, nil} before the host served one.
served(Name) ->
    case persistent_term:get({?MODULE, Name}, undefined) of
        undefined -> {error, nil};
        Port -> {ok, Port}
    end.
