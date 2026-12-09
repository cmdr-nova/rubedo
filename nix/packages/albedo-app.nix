{
  lib,
  stdenv,
  darwin,
}:
# Static macOS application bundle that carries the `systems.albedo.daemon`
# bundle identifier and execs `ALBEDO_BIN` (set by the LaunchAgent) or `albedo`
# on PATH. Keeping this bundle free of references to the `albedo` package
# preserves its binary and code-signature cdhash across every Albedo update so
# macOS TCC grants (Full Disk Access, App Management, Automation) survive.
stdenv.mkDerivation {
  pname = "albedo-app";
  version = "1.0";

  dontUnpack = true;
  dontConfigure = true;

  nativeBuildInputs = [darwin.sigtool];

  launcherSource = ''
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
      (void)argc;
      const char *raw = getenv("ALBEDO_BIN");
      if (raw != NULL && raw[0] != '\0') {
        char *target = strdup(raw);
        if (target == NULL) {
          perror("albedo-app: strdup");
          return 127;
        }
        unsetenv("ALBEDO_BIN");
        argv[0] = target;
        execv(target, argv);
        perror("albedo-app: execv");
        return 127;
      }
      argv[0] = "albedo";
      execvp("albedo", argv);
      perror("albedo-app: execvp");
      return 127;
    }
  '';

  buildPhase = ''
    runHook preBuild
    printf '%s' "$launcherSource" > main.c
    "$CC" -O2 -Wall -Wextra -Werror -o albedo main.c
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    app="$out/Applications/Albedo.app"
    mkdir -p "$app/Contents/MacOS"
    install -m 755 albedo "$app/Contents/MacOS/albedo"
    cat > "$app/Contents/Info.plist" <<'EOF'
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>CFBundleDevelopmentRegion</key><string>en</string>
      <key>CFBundleExecutable</key><string>albedo</string>
      <key>CFBundleIdentifier</key><string>systems.albedo.daemon</string>
      <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
      <key>CFBundleName</key><string>Albedo</string>
      <key>CFBundlePackageType</key><string>APPL</string>
      <key>CFBundleShortVersionString</key><string>1.0</string>
      <key>CFBundleVersion</key><string>1</string>
      <key>LSBackgroundOnly</key><true/>
      <key>LSUIElement</key><true/>
    </dict>
    </plist>
    EOF
    codesign -s - -i systems.albedo.daemon -f "$app"
    runHook postInstall
  '';

  # Do not re-sign or strip after installPhase, which would alter the bundle
  # signature bound to Info.plist.
  dontFixup = true;

  meta = {
    description = "macOS application bundle carrying the Albedo daemon bundle identifier";
    platforms = lib.platforms.darwin;
  };
}
