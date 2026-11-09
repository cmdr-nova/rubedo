{albedoPackage}: {
  config,
  lib,
  pkgs,
  ...
}: let
  client = config.programs.albedo;
  service = config.services.albedo;
  jsonFormat = pkgs.formats.json {};
  allowedDocuments = ["config" "extensions" "capabilities" "picker"];
  unsupportedDocuments = lib.filter (name: !(lib.elem name allowedDocuments)) (lib.attrNames service.settings);
  documents = lib.filterAttrs (_: value: value != {}) service.settings;
  staticSettings = lib.mapAttrs (name: value: jsonFormat.generate "albedo-${name}.json" value) documents;
  settingsMergeScript = lib.concatStrings (lib.mapAttrsToList (name: file:
    lib.hm.generators.mkImpureConfigMerger {
      inherit pkgs;
      staticSettings = file;
      format = "json";
      empty = "{}";
      jqOperation = "$dynamic * $static";
      path = "${albedoHome}/${name}.json";
      mode = "600";
    })
  staticSettings);
  albedoHome = "${config.home.homeDirectory}/.albedo";
  defaultServicePath = lib.makeBinPath (
    [config.home.profileDirectory] ++ lib.optional (config.nix.package != null) config.nix.package
  );
  servicePath =
    if pkgs.stdenv.hostPlatform.isLinux
    then config.systemd.user.sessionVariables.PATH or defaultServicePath
    else defaultServicePath;
  environment = {
    ALBEDO_HOME = albedoHome;
    PATH = servicePath;
  };
  # systemd and the CLI's unit renderer reject newlines and NUL in service values.
  homeHasControlCharacters = builtins.match ".*[[:cntrl:]].*" albedoHome != null;
  logPath = "${albedoHome}/daemon.log";
  executable = lib.getExe' service.package "albedo";
  escapeSystemdSpecifiers = lib.replaceStrings ["%"] ["%%"];
  quoteSystemdWord = value: "\"${lib.escape ["\\" "\""] (escapeSystemdSpecifiers value)}\"";
  nativeActivation =
    if pkgs.stdenv.hostPlatform.isLinux
    then "reloadSystemd"
    else "setupLaunchAgents";
in {
  options.programs.albedo = {
    enable = lib.mkEnableOption "the albedo terminal client";
    package = lib.mkOption {
      type = lib.types.package;
      default = albedoPackage;
      defaultText = lib.literalMD "The albedo package from this flake.";
      description = "Package providing the albedo terminal client.";
    };
  };
  options.services.albedo = {
    enable = lib.mkEnableOption "the albedo daemon as a login user service";
    settings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf jsonFormat.type);
      default = {};
      example = lib.literalExpression ''
        {
          config.active = "local";
          config.providers.local = {
            extension = "openai";
            baseUrl = "http://127.0.0.1:8000/v1";
            protocol = "chat_completions";
            model = "your-served-model";
          };
          extensions.enabled.mcp = true;
          picker.thinking = true;
        }
      '';
      description = ''
        Native JSON objects for config.json, extensions.json, capabilities.json,
        and picker.json under ~/.albedo, keyed by basename without .json.
        Activation merges declared values recursively over the existing files.
        Undeclared keys survive, arrays are replaced, and removing a declaration
        leaves its last stored value. Values enter the world-readable Nix store,
        so never put secrets here. Stop the daemon and other Albedo writers
        before activating. See docs/home-manager.md for details.
      '';
    };
    package = lib.mkOption {
      type = lib.types.package;
      default = client.package;
      defaultText = lib.literalExpression "config.programs.albedo.package";
      description = "Package providing bin/albedo daemon --serve.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf client.enable {home.packages = [client.package];})
    (lib.mkIf service.enable {
      assertions = [
        {
          assertion = unsupportedDocuments == [];
          message = "Unsupported Albedo settings documents: ${lib.concatStringsSep ", " unsupportedDocuments}. Allowed: ${lib.concatStringsSep ", " allowedDocuments}.";
        }
        {
          assertion = !homeHasControlCharacters;
          message = "The albedo service home must not contain control characters.";
        }
        {
          assertion = !pkgs.stdenv.hostPlatform.isDarwin || builtins.match ".*[{}].*" albedoHome == null;
          message = "The albedo service home must not contain braces on macOS.";
        }
      ];
      home.activation.checkAlbedoHome = lib.hm.dag.entryBefore ["writeBoundary"] ''
        albedoHome=${lib.escapeShellArg albedoHome}
        if [[ ! -d "$albedoHome" && ( -e "$albedoHome" || -L "$albedoHome" ) ]]; then
          errorEcho "Cannot create albedo home: $albedoHome is not a directory"
          exit 1
        fi
      '';
      home.activation.albedoHome = lib.hm.dag.entryBetween [nativeActivation] ["writeBoundary"] ''
        albedoHome=${lib.escapeShellArg albedoHome}
        if [[ -d "$albedoHome" ]]; then
          :
        elif [[ -e "$albedoHome" || -L "$albedoHome" ]]; then
          errorEcho "Cannot create albedo home: $albedoHome is not a directory"
          exit 1
        else
          run ${pkgs.coreutils}/bin/install -d -m 700 -- "$albedoHome"
        fi
      '';
    })
    (lib.mkIf (service.enable && documents != {}) {
      home.activation.checkAlbedoSettings = lib.hm.dag.entryBefore ["writeBoundary"] ''
        journal=${lib.escapeShellArg "${albedoHome}/.settings-recovery"}
        # Recovery contents may contain credentials; check only existence.
        if [[ -e "$journal" || -L "$journal" ]]; then
          errorEcho "Pending Albedo settings recovery at $journal; let Albedo finish recovery, stop it, then activate again."
          exit 1
        fi
      '';
      home.activation.albedoSettings = lib.hm.dag.entryBetween [nativeActivation] ["linkGeneration" "albedoHome"] settingsMergeScript;
    })
    (lib.mkIf (service.enable && pkgs.stdenv.hostPlatform.isLinux) {
      systemd.user.services.albedo = {
        Unit = {
          Description = "albedo daemon";
          StartLimitIntervalSec = 60;
          StartLimitBurst = 5;
          X-Restart-Triggers = lib.mkIf (documents != {}) (lib.attrValues staticSettings);
        };
        Service = {
          Type = "exec";
          ExecStart = ":${quoteSystemdWord executable} daemon --serve";
          Environment = lib.mapAttrsToList (name: value: quoteSystemdWord "${name}=${value}") environment;
          KillMode = "process";
          Restart = "on-failure";
          RestartSec = 3;
          RestartPreventExitStatus = 75;
          TimeoutStopSec = 45;
          StandardOutput = "append:${escapeSystemdSpecifiers logPath}";
          StandardError = "append:${escapeSystemdSpecifiers logPath}";
        };
        Install.WantedBy = ["default.target"];
      };
    })
    (lib.mkIf (service.enable && pkgs.stdenv.hostPlatform.isDarwin) {
      launchd.agents.albedo-daemon = {
        enable = true;
        restartTriggers = lib.mkIf (documents != {}) (lib.attrValues staticSettings);
        config = {
          Label = "systems.albedo.daemon";
          ProgramArguments = [executable "daemon" "--serve"];
          EnvironmentVariables = environment;
          RunAtLoad = true;
          KeepAlive.SuccessfulExit = false;
          AbandonProcessGroup = true;
          ExitTimeOut = 45;
          StandardOutPath = logPath;
          StandardErrorPath = logPath;
        };
      };
    })
  ];
}
