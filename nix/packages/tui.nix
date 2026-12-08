{
  lib,
  stdenv,
  go_1_27,
  buildGoApplication,
  python315,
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
      # Fixtures the Go tests share with other languages' tests.
      ../../test/fixtures/artifact-message-limit.json
      ../../test/fixtures/pairing-invitations.json
    ];
  };
in
  (buildGoApplication {
    pname = "albedo-client";
    version = "1.0.0";
    src = tuiSource;
    pwd = ../../cli;
    modules = ../../cli/gomod2nix.toml;
    go = go_1_27;
    modRoot = "cli";
    subPackages = ["cmd/albedo" "cmd/albedo-acp" "cmd/albedo-server" "cmd/albedo-tui" "cmd/albedo-web"];
    disableGoCache = true;
    enableParallelBuilding = true;
    nativeBuildInputs = [python315 makeBinaryWrapper];
    ALBEDO_NO_BROWSER = "1";
    ALBEDO_TEST_DAEMON = "${daemon}/bin/albedo-daemon";
    postInstall = ''
      # Keep the dispatcher's siblings together. The server package owns the
      # public albedo-server command when both packages share a profile.
      mkdir -p $out/libexec
      mv $out/bin $out/libexec/albedo
      mkdir $out/bin
      for name in albedo albedo-{acp,tui,web}; do
        ln -s ../libexec/albedo/$name $out/bin/$name
      done
      wrapProgram $out/libexec/albedo/albedo-tui --inherit-argv0 \
        ${lib.optionalString (clipboardTools != []) "--prefix PATH : ${lib.makeBinPath clipboardTools}"}
    '';
    meta = {
      description = "Terminal client for Albedo";
      license = with lib.licenses; [agpl3Only classpathException20];
      mainProgram = "albedo";
      platforms = lib.platforms.unix;
    };
  })
  .overrideAttrs {
    # buildGoApplication passes pwd and modules through to stdenv.mkDerivation;
    # clear them so non-Go files under cli/ do not invalidate albedo-client.
    pwd = null;
    modules = null;
  }
