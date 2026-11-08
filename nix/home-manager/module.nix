{albedoPackage}: {
  config,
  lib,
  pkgs,
  ...
}: let
  client = config.programs.albedo;
  service = config.services.albedo;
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
  # Nix's control-character regex covers ASCII; Go also rejects Unicode U+0080 through U+009F.
  c1ControlCharacters = map (code: builtins.fromJSON ''"\u00${lib.toLower (lib.toHexString code)}"'') (lib.range 128 159);
  homeHasControlCharacters =
    builtins.match ".*[[:cntrl:]].*" albedoHome
    != null
    || lib.any (character: lib.hasInfix character albedoHome) c1ControlCharacters;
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
    (lib.mkIf (service.enable && pkgs.stdenv.hostPlatform.isLinux) {
      systemd.user.services.albedo = {
        Unit = {
          Description = "albedo daemon";
          StartLimitIntervalSec = 60;
          StartLimitBurst = 5;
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
