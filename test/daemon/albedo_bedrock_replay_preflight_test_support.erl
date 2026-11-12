%% File capabilities only. Every profile and ledger lives in a disposable home;
%% the Gleam fixture owns validation and uses a provider that cannot do I/O.
-module(albedo_bedrock_replay_preflight_test_support).
-export([with_home/1, settings_bytes/1]).

with_home(Run) ->
    Home = unicode:characters_to_binary(
        filename:join(
            os:getenv("TMPDIR", "/tmp"),
            "albedo-replay-preflight-" ++ binary_to_list('albedo@harness@sdk@ids':random_hex(16))
        )
    ),
    ok = file:make_dir(Home),
    Base = #{
        <<"extension">> => <<"bedrock">>,
        <<"model">> => <<"fixture-origin">>,
        <<"baseUrl">> => <<"https://bedrock-runtime.us-east-1.amazonaws.com">>,
        <<"protocol">> => <<"chat_completions">>
    },
    Config = #{
        <<"active">> => <<"converse">>,
        <<"providers">> => #{
            <<"converse">> => Base#{<<"api">> => <<"converse">>},
            <<"messages">> => Base#{<<"api">> => <<"messages">>},
            <<"legacy">> => Base,
            <<"other">> => Base#{<<"extension">> => <<"openai">>, <<"api">> => <<"converse">>}
        }
    },
    ok = file:write_file(filename:join(Home, <<"config.json">>), json:encode(Config)),
    try
        Run(Home)
    after
        ok = file:del_dir_r(Home)
    end.

settings_bytes(Home) ->
    {ok, Bytes} = file:read_file(filename:join(Home, <<"config.json">>)),
    Bytes.
