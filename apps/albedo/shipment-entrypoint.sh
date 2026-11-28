#!/bin/sh
set -eu
shift # The daemon wrapper supplies "run".
exec erl -pa "$(dirname "$0")"/*/ebin -noshell -eval '
    io:setopts(standard_io, [binary, {encoding, utf8}]),
    io:setopts(standard_error, [{encoding, utf8}]),
    {ok, _} = application:ensure_all_started(albedo),
    albedo:main(),
    init:stop().' -extra "$@"
