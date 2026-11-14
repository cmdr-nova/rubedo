%% Verify the credential-bearing transport rejects destination confusion before
%% opening a socket. Native calls exercise the boundary even if settings validation
%% is bypassed; no credential store or external provider is involved.
-module(albedo_codex_images_test).
-include_lib("eunit/include/eunit.hrl").

credential_destination_test() ->
    Previous = os:getenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT"),
    try
        os:unsetenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT"),
        [
            rejected(Url, <<"private-token">>, <<"private-account">>)
         || Url <- [
                <<"https://example.invalid/backend-api/codex/images/generations">>,
                <<"http://127.0.0.1:1/images/generations">>,
                <<"https://chatgpt.com@127.0.0.1/backend-api/codex/images/generations">>,
                <<"https://chatgpt.com:444/backend-api/codex/images/generations">>,
                <<"https://chatgpt.com/backend-api/codex/images/generations?other=1">>,
                <<"https://chatgpt.com/backend-api/codex/images/generations#other">>,
                <<"https://chatgpt.com/other/images/generations">>
            ]
        ],
        Url = <<"https://chatgpt.com/backend-api/codex/images/generations">>,
        os:putenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT", "http://127.0.0.1:1"),
        rejected(Url, <<"private-token">>, <<"image-fixture-account">>),
        rejected(Url, <<"image-fixture-access">>, <<"private-account">>),
        [
            begin
                os:putenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT", Endpoint),
                rejected(Url, <<"image-fixture-access">>, <<"image-fixture-account">>)
            end
         || Endpoint <- [
                "https://example.invalid",
                "http://127.0.0.1:1?x=1",
                "http://user@127.0.0.1:1",
                "http://127.0.0.1:1#x"
            ]
        ]
    after
        case Previous of
            false -> os:unsetenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT");
            Value -> os:putenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT", Value)
        end
    end.

rejected(Url, Token, Account) ->
    ?assertMatch(
        {error, _},
        'albedo@harness@extensions@codex@images':post(
            Url, Token, Account, <<"s">>, <<"c">>, <<"{}">>
        )
    ).
