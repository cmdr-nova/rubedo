%% The boot code snapshot and preload live in boot_code.gleam. albedo_sigterm
%% (Erlang) still calls cleanup/0 by this name, and its test replaces this
%% module with a stub, so the entry point stays here.
-module(albedo_code).
-export([cleanup/0]).

cleanup() -> 'albedo@lifecycle@boot_code':cleanup().
