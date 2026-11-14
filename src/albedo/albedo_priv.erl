%% Where albedo's priv directory is. The daemon, the harness, the SDK and
%% extension natives all read files from it, so it lives outside each of them.
%%
%% A checkout's build tree links albedo's priv to the source priv, and a
%% rebuild by another toolchain deletes that link under a running daemon
%% until it relinks it. The daemon pins the link's target once at boot, and
%% dir/0 answers that target from then on.
-module(albedo_priv).
-export([pin/0, dir/0]).

pin() ->
    case code:priv_dir(albedo) of
        {error, _} ->
            ok;
        Priv ->
            Resolved =
                case file:read_link(Priv) of
                    {ok, Target} -> filename:absname(Target, filename:dirname(Priv));
                    {error, _} -> Priv
                end,
            persistent_term:put({?MODULE, priv}, Resolved)
    end.

%% code:priv_dir(albedo), with a priv link resolved at boot.
dir() ->
    case persistent_term:get({?MODULE, priv}, undefined) of
        undefined -> code:priv_dir(albedo);
        Priv -> Priv
    end.
