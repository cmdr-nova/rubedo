%% Forwarder for harness/kernel/environment.gleam, which binds the trusted
%% bundle's environment by this module name. harness/trust.gleam owns the
%% behavior. Remove this once that binding names the Gleam module.
-module(albedo_trust).
-export([environment/0]).

environment() -> 'albedo@harness@trust':environment().
