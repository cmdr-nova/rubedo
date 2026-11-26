{
  lib,
  runCommand,
  albedo,
}: let
  version = lib.removePrefix "albedo-" albedo.name;
in
  runCommand "albedo-app-${version}" {
    meta = {
      description = "macOS application bundle carrying the Albedo daemon bundle identifier";
      platforms = lib.platforms.darwin;
    };
  } ''
    # macOS attributes privacy permissions to the bundle that owns an executable,
    # so the daemon needs one even though it never draws a window. The binary stays
    # a symlink into the store: the bundle is identity, not a second copy.
    app="$out/Albedo.app"
    mkdir -p "$app/Contents/MacOS"
    ln -s ${albedo}/bin/albedo "$app/Contents/MacOS/albedo"
    cat > "$app/Contents/Info.plist" <<EOF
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
      <key>CFBundleShortVersionString</key><string>${version}</string>
      <key>CFBundleVersion</key><string>${version}</string>
      <key>LSBackgroundOnly</key><true/>
      <key>LSUIElement</key><true/>
    </dict>
    </plist>
    EOF
  ''
