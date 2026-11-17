{
  lib,
  stdenv,
  buildGoModule,
  python311,
  makeBinaryWrapper,
  wl-clipboard,
  xclip,
  daemon,
}: let
  clipboardTools = lib.optionals stdenv.hostPlatform.isLinux [wl-clipboard xclip];
  tuiSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../cli/go.mod
      ../../cli/go.sum
      ../../cli/cmd
      ../../cli/internal
      ../../cli/third_party
      ../../apps/albedo/test/fixtures/build-digest
      ../../apps/albedo/test/fixtures/search
    ];
  };
in
  buildGoModule {
    pname = "albedo-client";
    version = "1.0.0";
    src = tuiSource;
    modRoot = "cli";
    subPackages = ["cmd/albedo"];
    vendorHash = "sha256-cJ8XAVYtp1DIW4shqRfimqg9MOjw7P+gqGq3qH9MVZ0=";
    nativeBuildInputs = [python311 makeBinaryWrapper];
    ALBEDO_NO_BROWSER = "1";
    ALBEDO_TEST_DAEMON = "${daemon}/bin/albedo-daemon";
    postInstall = ''
      wrapProgram $out/bin/albedo --inherit-argv0 \
        ${lib.optionalString (clipboardTools != []) "--prefix PATH : ${lib.makeBinPath clipboardTools}"}
    '';
    meta = {
      description = "Charm terminal client for the albedo coding agent";
      license = with lib.licenses; [agpl3Only classpathException20];
      mainProgram = "albedo";
      platforms = lib.platforms.unix;
    };
  }
