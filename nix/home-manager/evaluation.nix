# Evaluate the public module on both platforms without building the full package.
{
  inputs,
  self,
  system,
}: let
  pkgs = import inputs.nixpkgs {inherit system;};
  inherit (pkgs) lib;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  homeDirectory = "/tmp/albedo-home-manager-check";
  specialHomeDirectory = "/tmp/albedo home % $ \"";
  serviceName =
    if isLinux
    then "albedo"
    else "systems.albedo.daemon";
  customPath = "/custom/bin:/usr/bin";
  samplePackage = (pkgs.writeShellScriptBin "albedo" "exit 0").overrideAttrs (_: {
    name = "custom-daemon";
    meta = {};
  });
  evaluate = settings:
    inputs.home-manager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = [
        self.homeModules.default
        {
          home = {
            username = "albedo-check";
            inherit homeDirectory;
            stateVersion = "25.11";
          };
        }
        {config = settings;}
      ];
    };
  settings = {
    capabilities.global.skills.example = false;
    config = {
      active = "local";
      providers.local.model = "declared";
      models = ["declared"];
    };
    extensions.subagents.maxOpenChildren = 8;
    picker.thinking = true;
  };
  settingsCase = declarations:
    evaluate {
      services.albedo = {
        enable = true;
        package = samplePackage;
        settings = declarations;
      };
    };
  triggers = evaluated:
    map toString (
      if isLinux
      then evaluated.config.systemd.user.services.albedo.Unit.X-Restart-Triggers or []
      else evaluated.config.launchd.agents.albedo-daemon.restartTriggers or []
    );
  skillDirectory = pkgs.linkFarm "albedo-example-skill" [
    {
      name = "SKILL.md";
      path = pkgs.writeText "example-skill" ''
        ---
        name: example
        description: Example skill.
        ---
        Read resources/example.txt.
      '';
    }
    {
      name = "resources/example.txt";
      path = pkgs.writeText "example-resource" "Skill resource.\n";
    }
  ];
  cases = {
    disabled = evaluate {};
    disabledSkills = evaluate {programs.albedo.skills.example = skillDirectory;};
    clientSkills = evaluate {
      programs.albedo = {
        enable = true;
        package = samplePackage;
        skills.example = skillDirectory;
      };
    };
    serviceSkills = evaluate {
      services.albedo = {
        enable = true;
        package = samplePackage;
      };
      programs.albedo.skills.example = skillDirectory;
    };
    client = evaluate {programs.albedo.enable = true;};
    service = evaluate {
      services.albedo.enable = true;
      services.albedo.package = samplePackage;
    };
    settings = settingsCase settings;
    emptySettings = settingsCase {
      config = {};
      picker = {};
    };
    filteredSettings = settingsCase (settings // {picker = {};});
    disabledSettings = evaluate {services.albedo.settings = settings;};
    both = evaluate {
      home.homeDirectory = lib.mkForce specialHomeDirectory;
      programs.albedo.enable = true;
      programs.albedo.package = samplePackage;
      services.albedo.enable = true;
    };
  };
  # programs.mcp.servers as a user would write them, covering each shape
  # Albedo imports differently.
  sharedMcpServers = {
    everything = {
      command = "npx";
      args = ["-y" "@modelcontextprotocol/server-everything"];
      env.LOG_LEVEL = "debug";
      # Albedo-only fields pass through the shared schema.
      callTimeoutMs = 30000;
    };
    # The secret file does not exist: evaluation must never read it.
    codeberg = {
      command = "/path/to/forgejo-mcp";
      args = ["transport" "stdio"];
      env.FORGEJO_ACCESS_TOKEN.file = "/run/secrets/missing-codeberg-token";
    };
    context7 = {
      url = "https://mcp.context7.com/mcp";
      headers = {
        CONTEXT7_API_KEY = "{env:CONTEXT7_API_KEY}";
        X-Client = "albedo";
      };
    };
  };
  mcpCase = {
    servers ? sharedMcpServers,
    sharedEnabled ? true,
    # Pass integration = {}; to test the module's default.
    integration ? {enableMcpIntegration = true;},
    settings ? {},
  }:
    evaluate {
      programs.mcp = {
        enable = sharedEnabled;
        inherit servers;
      };
      services.albedo =
        integration
        // {
          enable = true;
          package = samplePackage;
          inherit settings;
        };
    };
  mcpOverride = mcpCase {
    settings.extensions = {
      enabled.mcp = false;
      mcp.servers.context7 = {
        type = "stdio";
        command = "replacement";
        env.TOKEN.env = "REPLACEMENT_TOKEN";
      };
    };
  };
  pickerOnly = {picker.thinking = true;};
  # Without an effective import the settings documents stay as declared.
  importHasNoEffect = arguments: triggers (mcpCase (arguments // {settings = pickerOnly;})) == triggers (settingsCase pickerOnly);
  rejectsMcpServers = servers: !(builtins.tryEval (builtins.deepSeq (mcpCase {inherit servers;}).activationPackage.drvPath true)).success;
  pathOverride = evaluate (lib.mkMerge [
    {services.albedo.enable = true;}
    (lib.mkIf isLinux {systemd.user.sessionVariables.PATH = customPath;})
    (lib.mkIf (!isLinux) {
      launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH = lib.mkForce customPath;
    })
  ]);
  withNix =
    (evaluate {
      services.albedo.enable = true;
      nix.package = pkgs.nix;
    }).config;
  expectedNixPath = lib.makeBinPath [withNix.home.profileDirectory pkgs.nix];
  configuredNixAvailable =
    if isLinux
    then lib.elem "\"PATH=${expectedNixPath}\"" withNix.systemd.user.services.${serviceName}.Service.Environment
    else withNix.launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH == expectedNixPath;
  checkConfiguration = evaluated: let
    configuration = evaluated.config;
    clientEnabled = configuration.programs.albedo.enable;
    serviceEnabled = configuration.services.albedo.enable;
    serviceDeclared =
      if isLinux
      then configuration.systemd.user.services != {}
      else configuration.launchd.agents.albedo-daemon.enable or false;
    documents = lib.filterAttrs (_: value: value != {}) configuration.services.albedo.settings;
    managesSettings = serviceEnabled && documents != {};
    expectedTriggers = lib.optionals managesSettings (lib.mapAttrsToList
      (name: value: toString ((pkgs.formats.json {}).generate "albedo-${name}.json" value))
      documents);
    activationOrder = map (entry: entry.name) (inputs.home-manager.lib.hm.dag.topoSort configuration.home.activation).result;
    position = name:
      lib.lists.findFirstIndex (entry: entry == name)
      (throw "Missing activation entry ${name}")
      activationOrder;
    runsBefore = earlier: later: position earlier < position later;
    nativeActivation =
      if isLinux
      then "reloadSystemd"
      else "setupLaunchAgents";
    settingsOrdered =
      !(configuration.home.activation ? albedoSettings)
      || (runsBefore "checkAlbedoSettings" "writeBoundary"
        && runsBefore "albedoHome" "albedoSettings"
        && runsBefore "linkGeneration" "albedoSettings"
        && runsBefore "albedoSettings" nativeActivation);
    activationOrdered =
      !serviceEnabled
      || (
        runsBefore "checkAlbedoHome" "writeBoundary"
        && runsBefore "writeBoundary" "albedoHome"
        && runsBefore "albedoHome" nativeActivation
      );
  in
    assert lib.assertMsg (lib.all (entry: entry.assertion) configuration.assertions) "Albedo module assertions failed";
    assert lib.assertMsg (lib.elem configuration.programs.albedo.package configuration.home.packages == clientEnabled) "Client enable does not match package installation";
    assert lib.assertMsg (serviceDeclared == serviceEnabled) "Service enable does not match its declaration";
    assert lib.assertMsg (clientEnabled || !serviceEnabled || !(lib.elem configuration.services.albedo.package configuration.home.packages)) "Service-only enable installed a client";
    assert lib.assertMsg ((configuration.home.activation ? albedoSettings)
      == managesSettings
      && (configuration.home.activation ? checkAlbedoSettings) == managesSettings) "Settings activation enable mismatch";
    assert lib.assertMsg (triggers evaluated == expectedTriggers) "Settings restart triggers mismatch";
    assert lib.assertMsg settingsOrdered "Settings activation order changed";
    assert lib.assertMsg activationOrdered "Albedo activation order changed";
      evaluated.activationPackage.drvPath;
  rejectsHome = home: let
    evaluated = evaluate {
      home.homeDirectory = lib.mkForce home;
      services.albedo.enable = true;
    };
    result = builtins.tryEval (builtins.deepSeq evaluated.activationPackage.drvPath true);
  in
    !result.success;
  rejectsSettings = declarations:
    !(builtins.tryEval (builtins.deepSeq (settingsCase declarations).activationPackage.drvPath true)).success;
  invalidHomes = ["/tmp/invalid\nhome"] ++ lib.optional (!isLinux) "/tmp/invalid{home}";
  pathOverrideWorks =
    if isLinux
    then lib.elem "\"PATH=${customPath}\"" pathOverride.config.systemd.user.services.${serviceName}.Service.Environment
    else pathOverride.config.launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH == customPath;
in
  assert !(cases.disabledSkills.config.home.file ? ".albedo/skills/example");
  assert lib.all (evaluated:
    evaluated.config.home.file.".albedo/skills/example".source == skillDirectory)
  [cases.clientSkills cases.serviceSkills];
  assert lib.assertMsg (lib.all rejectsHome invalidHomes) "Unsupported home path was accepted";
  assert lib.assertMsg (lib.all rejectsSettings [{sessions.value = true;} {config = 1;} {config = [];}]) "Invalid settings accepted";
  assert triggers cases.settings == triggers (settingsCase settings);
  assert triggers cases.settings != triggers (settingsCase (settings // {picker.thinking = false;}));
  assert lib.assertMsg pathOverrideWorks "Native service PATH override was ignored";
  assert lib.assertMsg (lib.all importHasNoEffect [{integration = {};} {sharedEnabled = false;} {servers = {};}]) "An inactive MCP import changed settings";
  assert lib.assertMsg (triggers (mcpCase {}) != triggers (mcpCase {servers = sharedMcpServers // {everything.command = "uvx";};})) "Changing an imported MCP server does not restart the daemon";
  assert lib.assertMsg (lib.all rejectsMcpServers [
    {"bad name".command = "server";}
    {
      events = {
        url = "https://example.com/sse";
        type = "sse";
      };
    }
    {
      partial = {
        url = "https://example.com/mcp";
        headers.Authorization = "Bearer {env:TOKEN}";
      };
    }
  ]) "Unsupported MCP import accepted";
  assert lib.assertMsg configuredNixAvailable "Configured Nix package is missing from the service PATH";
  assert cases.service.config.programs.albedo.package == self.packages.${system}.albedo;
  assert !(cases.service.config.services.albedo.package.meta ? mainProgram);
  assert cases.disabled.config.services.albedo.package == cases.disabled.config.programs.albedo.package;
  assert cases.both.config.services.albedo.package == cases.both.config.programs.albedo.package;
    builtins.deepSeq (map checkConfiguration (builtins.attrValues cases)) {
      inherit cases homeDirectory specialHomeDirectory serviceName skillDirectory;
      inherit mcpOverride;
      mcpImport = mcpCase {};
      passed = true;
    }
