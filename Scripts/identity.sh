# What the app is called and how macOS knows it, for the build scripts. Sourced, not run.
# Resources/Info.plist is where the bundle's name, program and identifier are set, so they are read from there.
PLIST="$ROOT/Resources/Info.plist"
APP_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$PLIST")"
EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
# What Swift Package Manager calls the program it builds.
PRODUCT="Dotbucket"

# Puts the program, the Info.plist and the icon into a bundle at $1, from the build products in $2.
assemble_bundle() {
  local app="$1" bin="$2"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$bin/$PRODUCT" "$app/Contents/MacOS/$EXECUTABLE"
  cp "$PLIST" "$app/Contents/Info.plist"
  [ ! -f "$ROOT/Resources/AppIcon.icns" ] || cp "$ROOT/Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
  echo -n "APPL????" > "$app/Contents/PkgInfo"
}
