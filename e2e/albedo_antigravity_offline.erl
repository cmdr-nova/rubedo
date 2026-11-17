-module(albedo_antigravity_offline).
-export([route/4]).

%% Only the private snapshot calls this module. Neither the destination nor
%% the permitted home is supplied by a provider profile or environment flag.
route(
    <<"https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse">>,
    Headers,
    Target,
    Home
) ->
    Tokens = [Value || {Name, Value} <- Headers, string:lowercase(Name) =:= <<"authorization">>],
    case
        Tokens =:= [<<"Bearer fixture-antigravity">>] andalso valid_target(Target) andalso
            os:getenv("ALBEDO_HOME") =:= binary_to_list(Home) andalso
            file:read_file(filename:join(binary_to_list(Home), ".antigravity-offline")) =:=
                {ok, <<"offline fixture\n">>}
    of
        true -> <<Target/binary, "/v1internal:streamGenerateContent?alt=sse">>;
        false -> <<>>
    end;
route(_, _, _, _) ->
    <<>>.

valid_target(Target) ->
    try uri_string:parse(Target) of
        #{scheme := <<"http">>, host := <<"127.0.0.1">>, port := Port, path := Path} = Parts ->
            lists:sort(maps:keys(Parts)) =:= [host, path, port, scheme] andalso
                Port > 0 andalso Port < 65536 andalso
                re:run(Path, <<"^/t/[0-9]+$">>, [{capture, none}]) =:= match;
        _ ->
            false
    catch
        _:_ -> false
    end.
