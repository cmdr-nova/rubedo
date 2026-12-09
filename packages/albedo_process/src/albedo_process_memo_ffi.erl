%% Gleam cannot construct a fixed opaque process.Name.
-module(albedo_process_memo_ffi).
-export([owner_name/0]).

owner_name() -> albedo_process_memo.
