-module(albedo_file_info_ffi).
-export([fields/1]).

-include_lib("kernel/include/file.hrl").

%% Gleam cannot access OTP record fields by name.
fields(#file_info{} = Info) ->
    {
        Info#file_info.type,
        Info#file_info.size,
        Info#file_info.mtime,
        Info#file_info.ctime,
        Info#file_info.mode,
        Info#file_info.major_device,
        Info#file_info.minor_device,
        Info#file_info.inode,
        Info#file_info.uid
    }.
