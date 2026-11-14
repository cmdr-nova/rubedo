%% Strict JSON request decoding for albedo/harness/sdk/http_api. OTP's json
%% decoder reports invalid input by raising, and the duplicate-key check
%% aborts the decode by raising from its callback, so this stays native. The
%% rest of the HTTP API contract lives in http_api.gleam.
-module(albedo_sdk_http_api).
-export([parse/1, timestamp/1]).

parse(Bytes) ->
    try
        Push = fun(Key, Value, Acc) ->
            case maps:is_key(Key, Acc) of
                true -> error(duplicate_key);
                false -> Acc#{Key => Value}
            end
        end,
        {Value, _, Rest} = json:decode(Bytes, nil, #{
            object_start => fun(_) -> #{} end,
            object_push => Push,
            object_finish => fun(Acc, Parent) -> {Acc, Parent} end
        }),
        case string:trim(Rest) of
            <<>> -> {ok, Value};
            _ -> {error, <<"JSON has trailing content">>}
        end
    catch
        error:duplicate_key -> {error, <<"JSON contains a duplicate key">>};
        _:_ -> {error, <<"request is not valid JSON">>}
    end.

%% For albedo_auth_accounts, which still calls this module. Gleam callers
%% use http_api.timestamp.
timestamp(Milliseconds) -> 'albedo@harness@sdk@http_api':timestamp(Milliseconds).
