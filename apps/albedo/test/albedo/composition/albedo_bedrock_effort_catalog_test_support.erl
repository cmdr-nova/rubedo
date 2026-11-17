%% Run the env-changing fixture in a disposable BEAM VM so parallel native
%% suites cannot borrow or overwrite its AWS profile/helper environment.
-module(albedo_bedrock_effort_catalog_test_support).
-export([fixtures/0, isolated_fixtures/0]).

fixtures() ->
    Erl = os:find_executable("erl"),
    Args =
        ["+S", "2:2", "+SDcpu", "1", "+SDio", "1", "+A", "1", "-pa"] ++
            code:get_path() ++
            [
                "-noshell",
                "-eval",
                "albedo_bedrock_effort_catalog_test_support:isolated_fixtures(), halt(0)."
            ],
    Port = open_port(
        {spawn_executable, Erl},
        [binary, exit_status, use_stdio, stderr_to_stdout, {args, Args}]
    ),
    await(Port, <<>>).

await(Port, Output) ->
    receive
        {Port, {data, Bytes}} -> await(Port, <<Output/binary, Bytes/binary>>);
        {Port, {exit_status, 0}} -> true;
        {Port, {exit_status, Status}} -> erlang:error({effort_fixture_failed, Status, Output})
    after 30000 ->
        try
            port_close(Port)
        catch
            _:_ -> ok
        end,
        erlang:error({effort_fixture_timeout, Output})
    end.

isolated_fixtures() ->
    Dir = filename:join(
        "/tmp",
        "albedo-bedrock-effort-" ++ os:getpid() ++ "-" ++
            integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = file:make_dir(Dir),
    Config = filename:join(Dir, "config"),
    Creds = filename:join(Dir, "credentials"),
    Calls = filename:join(Dir, "calls"),
    Helper = filename:join(Dir, "helper.py"),
    Vars = [
        {"HOME", Dir},
        {"ALBEDO_HOME", Dir},
        {"AWS_PROFILE", "fixture"},
        {"AWS_CONFIG_FILE", Config},
        {"AWS_SHARED_CREDENTIALS_FILE", Creds},
        {"AWS_REGION", "us-east-1"},
        {"AWS_DEFAULT_REGION", ""},
        {"AWS_ACCESS_KEY_ID", ""},
        {"AWS_SECRET_ACCESS_KEY", ""},
        {"AWS_SESSION_TOKEN", ""},
        {"AWS_BEARER_TOKEN_BEDROCK", ""}
    ],
    try
        [os:putenv(K, V) || {K, V} <- Vars],
        Python = os:find_executable("python3"),
        true = is_list(Python),
        ok = file:write_file(Helper, [
            "import pathlib,sys\npathlib.Path(",
            quote_python(Calls),
            ").open('a').write('called\\n')\nsys.exit(7)\n"
        ]),
        Command = ["\"", Python, "\" \"", Helper, "\""],
        ok = file:write_file(
            Config,
            ["[profile fixture]\nregion = us-east-1\ncredential_process = ", Command, "\n"]
        ),
        ok = file:write_file(filename:join(Dir, "config.json"), profiles()),
        nil = 'albedo@composition@bedrock_effort_catalog_test':verify(
            unicode:characters_to_binary(Dir), fun() ->
                case file:read_file(Calls) of
                    {error, enoent} -> 0;
                    {ok, Bytes} -> length(binary:matches(Bytes, <<"called\n">>))
                end
            end
        ),
        true
    after
        file:del_dir_r(Dir)
    end.

quote_python(Value) -> ["'", Value, "'"].

profiles() ->
    Base =
        <<"\"extension\":\"bedrock\",\"baseUrl\":\"https://bedrock-runtime.us-east-1.amazonaws.com\",\"model\":\"anthropic.claude-opus-4-6-v1\",\"protocol\":\"chat_completions\"">>,
    [
        "{\"active\":\"converse\",\"providers\":{",
        "\"converse\":{",
        Base,
        ",\"api\":\"converse\"},",
        "\"messages\":{",
        Base,
        ",\"api\":\"messages\"},",
        "\"legacy\":{",
        Base,
        "},",
        "\"invalid\":{",
        Base,
        ",\"api\":\"typo\"},",
        "\"other\":{\"extension\":\"openai\",\"model\":\"same\",\"protocol\":\"responses\",\"api\":\"converse\"}}}"
    ].
