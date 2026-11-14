-module(albedo_key_accounts_test_support).
-export([read/2]).

read(Base, Path) ->
    {ok, Contents} = file:read_file(filename:join(Base, Path)),
    Contents.
