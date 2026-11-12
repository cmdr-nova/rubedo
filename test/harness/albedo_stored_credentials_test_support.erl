-module(albedo_stored_credentials_test_support).
-export([readonly/2]).

readonly(Home, Enabled) ->
    ok = file:change_mode(
        Home,
        case Enabled of
            true -> 8#500;
            false -> 8#700
        end
    ),
    nil.
