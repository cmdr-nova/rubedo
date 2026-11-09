# Compare actual home-manager rendering with the samples consumed by Go tests.
{
  inputs,
  self,
  pkgs,
}: let
  inherit (pkgs) lib;
  evaluatePlatform = system: import ./evaluation.nix {inherit inputs self system;};
  nativeSystem = pkgs.stdenv.hostPlatform.system;
  native = evaluatePlatform nativeSystem;
  otherPlatforms = map evaluatePlatform (lib.remove nativeSystem ["x86_64-linux" "aarch64-darwin"]);
  configuration = native.cases.service.config;
  specialConfiguration = native.cases.both.config;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  fixtures = ../../cli/internal/loginservice/testdata/home-manager;
  fixtureName =
    if isLinux
    then "daemon.service"
    else "daemon.plist";
  escapeSystemdWord = lib.escape ["\\" "\""];
  escapeSystemdSpecifiers = lib.replaceStrings ["%"] ["%%"];
  expectedPath = config:
    lib.makeBinPath (
      [config.home.profileDirectory] ++ lib.optional (config.nix.package != null) config.nix.package
    );
  pathInSource = config:
    if isLinux
    then escapeSystemdWord (escapeSystemdSpecifiers (expectedPath config))
    else expectedPath config;
  # home-manager exposes its rendered agent directory in this builder command.
  # Retain its context so comparing the plist builds the upstream renderer.
  agentDirectory = let
    command = configuration.home.extraBuilderCommands;
    matched = builtins.match ''.*ln -s "([^"]+)" \$out/LaunchAgents.*'' command;
  in
    builtins.appendContext (builtins.head matched) (builtins.getContext command);
  source =
    if isLinux
    then configuration.xdg.configFile."systemd/user/${native.serviceName}.service".source
    else "${agentDirectory}/${native.serviceName}.plist";
  specialSource = specialConfiguration.xdg.configFile."systemd/user/albedo.service".source;
  directoryEntry = pkgs.writeText "albedo-home-entry" configuration.home.activation.albedoHome.data;
  preflightEntry = pkgs.writeText "albedo-home-preflight" configuration.home.activation.checkAlbedoHome.data;
  settingsEntry = pkgs.writeText "albedo-settings-entry" native.cases.settings.config.home.activation.albedoSettings.data;
  mcpOverrideEntry = pkgs.writeText "albedo-mcp-override-entry" native.mcpOverride.config.home.activation.albedoSettings.data;
  mcpSettingsEntry = pkgs.writeText "albedo-mcp-settings-entry" native.mcpImport.config.home.activation.albedoSettings.data;
  settingsPreflight = pkgs.writeText "albedo-settings-preflight" native.cases.settings.config.home.activation.checkAlbedoSettings.data;
  executable = lib.getExe' configuration.services.albedo.package "albedo";
  specialExecutable = lib.getExe' specialConfiguration.services.albedo.package "albedo";
  specialHome = "${native.specialHomeDirectory}/.albedo";
  escapedSpecialHome = escapeSystemdSpecifiers specialHome;
in
  assert native.passed && lib.all (platform: platform.passed) otherPlatforms;
    pkgs.runCommand "albedo-home-manager-check" {
      nativeBuildInputs = [pkgs.jq];
      homeManagerHelper = "${inputs.home-manager}/lib/bash/home-manager.sh";
    } ''
      substitute ${source} normalized \
        --replace-fail ${lib.escapeShellArg (pathInSource configuration)} '@PATH@' \
        --replace-fail ${lib.escapeShellArg "${native.homeDirectory}/.albedo"} '@HOME@' \
        --replace-fail ${lib.escapeShellArg executable} '@EXECUTABLE@'
      ${lib.optionalString (!isLinux) ''
        substituteInPlace normalized --replace-fail ${lib.escapeShellArg native.serviceName} '@LABEL@'
      ''}
      diff -u ${fixtures}/${fixtureName} normalized

      substitute ${directoryEntry} entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${preflightEntry} preflight --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${settingsEntry} settings-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${mcpOverrideEntry} mcp-override-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${mcpSettingsEntry} mcp-settings-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${settingsPreflight} settings-preflight --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      source ${./check-home.sh}

      # Check Home Manager's installed link, including the skill's resources.
      skill=${native.cases.clientSkills.config.home-files}/.albedo/skills/example
      test -L "$skill"
      cmp ${native.skillDirectory}/SKILL.md "$skill/SKILL.md"
      cmp ${native.skillDirectory}/resources/example.txt "$skill/resources/example.txt"

      mkdir "$out"
      cp normalized "$out/${fixtureName}"
      cp ${source} "$out/generated-${fixtureName}"
      cp ${directoryEntry} "$out/directory-entry"
      ${lib.optionalString isLinux ''
        cp ${specialSource} "$out/special.service"
        substitute "$out/special.service" special-normalized \
          --replace-fail ${lib.escapeShellArg (pathInSource specialConfiguration)} '@PATH@' \
          --replace-fail ${lib.escapeShellArg (escapeSystemdWord escapedSpecialHome)} '@HOME@' \
          --replace-fail ${lib.escapeShellArg escapedSpecialHome} '@HOME@' \
          --replace-fail ${lib.escapeShellArg specialExecutable} '@EXECUTABLE@'
        diff -u ${fixtures}/daemon.service special-normalized
      ''}
    ''
