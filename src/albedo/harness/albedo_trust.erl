-module(albedo_trust).
%% The CA roots albedo's TLS clients trust: the OS store without the roots an
%% incident has made unsafe. A platform may distrust a root in its own
%% verifier and leave it in the store OTP reads (macOS revokes during trust
%% evaluation), so OTP keeps trusting it until it is listed here.
-include_lib("public_key/include/public_key.hrl").
-export([cacerts/0, environment/0, without_blocked/1]).

%% SHA-256 of each root's SubjectPublicKeyInfo, so every certificate for the
%% key is caught however a store encodes it.
-define(BLOCKED, [
    %% emSign ECC Root CA - G3 and AAA Certificate Services (Comodo) both
    %% signed the eMudhra TLS intermediates whose keys leaked in 2026-10.
    <<16#8D417DB2DD8BF5E3084D1E3F196D583849D81BDD4C00C70B9D39369E96B8C782:256>>,
    <<16#BD153ED7B0434F6886B17BCE8BBE84ED340C7132D702A8F4FA318F756ECBD6F3:256>>
]).

%% Filtered again whenever the store changes (public_key:cacerts_load/1).
cacerts() ->
    Store = public_key:cacerts_get(),
    case persistent_term:get({?MODULE, cacerts}, undefined) of
        {Store, Trusted} -> Trusted;
        _ ->
            Trusted = without_blocked(Store),
            persistent_term:put({?MODULE, cacerts}, {Store, Trusted}),
            Trusted
    end.

%% SSL_CERT_FILE for the programs albedo starts, so their OpenSSL (Python's
%% ssl among them) trusts the same roots: a PEM of them, or of the bundle
%% SSL_CERT_FILE already names with the same roots left out. Empty when it
%% cannot be written.
environment() ->
    case cached(bundle, fun bundle/0) of
        none -> [];
        {Path, Pem} ->
            try
                case filelib:is_regular(Path) of
                    true -> ok;
                    false ->
                        Temp = <<Path/binary, ".", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
                        ok = filelib:ensure_dir(Path),
                        ok = file:write_file(Temp, Pem),
                        ok = file:rename(Temp, Path)
                end,
                [{"SSL_CERT_FILE", unicode:characters_to_list(Path)}]
            catch _:_ -> []
            end
    end.

without_blocked(Certs) ->
    [Cert || Cert <- Certs, not lists:member(spki_hash(Cert), ?BLOCKED)].

cached(Key, Make) ->
    case persistent_term:get({?MODULE, Key}, undefined) of
        undefined ->
            Value = Make(),
            persistent_term:put({?MODULE, Key}, Value),
            Value;
        Value -> Value
    end.

spki_hash(#cert{der = Der}) -> spki_hash(Der);
spki_hash(Der) ->
    %% The lenient decoder TLS uses, so malformed certs are matched too.
    try public_key:pkix_decode_cert(Der, otp) of
        #'OTPCertificate'{tbsCertificate = Tbs} ->
            Spki = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
            crypto:hash(sha256, public_key:pkix_encode('OTPSubjectPublicKeyInfo', Spki, otp))
    catch _:_ -> undecodable
    end.

bundle() ->
    try
        Ders = case os:getenv("SSL_CERT_FILE") of
            false -> [Der || #cert{der = Der} <- cacerts()];
            Given ->
                {ok, Bundle} = file:read_file(Given),
                without_blocked([Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(Bundle)])
        end,
        true = Ders =/= [],
        Pem = public_key:pem_encode([{'Certificate', Der, not_encrypted} || Der <- Ders]),
        Digest = binary:encode_hex(binary:part(crypto:hash(sha256, Pem), 0, 8), lowercase),
        {filename:join([albedo_extension_settings:home(), <<"cache">>, <<"ca-", Digest/binary, ".pem">>]), Pem}
    catch _:_ -> none
    end.
