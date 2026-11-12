-module(albedo_claude_auth).
-export([identity/1]).

identity(Credential) ->
    maps:get(
        <<"accountId">>,
        Credential,
        maps:get(
            <<"email">>,
            Credential,
            'albedo@harness@credentials':fingerprint(maps:get(<<"refresh">>, Credential, <<>>))
        )
    ).
