-module(albedo_sdk_env).
%% Environment reads for `albedo/harness/sdk/env`.
-export([get/1]).

get(Name) ->
    case os:getenv(binary_to_list(Name)) of
        false -> <<>>;
        Value -> unicode:characters_to_binary(Value)
    end.
