-module(albedo_key_accounts_test_support).
-export([read/2, inline_is_limited/3]).

read(Base, Path) ->
    {ok, Contents} = file:read_file(filename:join(Base, Path)),
    Contents.

inline_is_limited(Home, Store, Profile) ->
    {ok, [Account]} = albedo_key_accounts:resolve(
        Home, Store, Profile, 'albedo@harness@sdk@key_environment':empty()
    ),
    maps:get(<<"limitedUntil">>, Account, 0) > erlang:system_time(millisecond).
