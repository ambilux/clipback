#!/bin/bash
# Builds Clipback directly with swiftc and packages it as build/Clipback.app
# (SwiftPM is deliberately not used; this works with just the Command Line Tools.)
# Then installs a copy as /Applications/Clipback.app. Use `./build.sh --no-install` to only build.
#
# Note: the app is ad-hoc signed, so macOS treats every rebuild as a new app and
# asks for Screen Recording permission again.
set -euo pipefail
cd "$(dirname "$0")"

INSTALL_APP=1
for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL_APP=0 ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

APP="build/Clipback.app"
BIN="build/Clipback"
BUNDLE_ID="dev.local.clipback"
INSTALLED="/Applications/Clipback.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
mkdir -p build

SOURCES=()
while IFS= read -r -d '' f; do SOURCES+=("$f"); done < <(find Sources -name '*.swift' -print0)

swiftc \
  -O \
  -swift-version 5 \
  -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" \
  -sdk "$(xcrun --show-sdk-path)" \
  "${SOURCES[@]}" \
  -o "$BIN"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Clipback"
cp "Resources/Info.plist" "$APP/Contents/Info.plist"
if commit=$(git rev-parse HEAD 2>/dev/null); then
  /usr/libexec/PlistBuddy -c "Add :ClipbackBuildCommit string $commit" "$APP/Contents/Info.plist" >/dev/null 2>&1 || \
    /usr/libexec/PlistBuddy -c "Set :ClipbackBuildCommit $commit" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
fi
if [[ -f Resources/AppIcon.icns ]]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
codesign --force --sign - "$APP" >/dev/null
echo "Done: $(pwd)/$APP"

if [[ $INSTALL_APP == 1 ]]; then
  # Only ever replace our own app.
  if [[ -e "$INSTALLED" ]]; then
    existing=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$INSTALLED/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$existing" != "$BUNDLE_ID" ]]; then
      echo "$INSTALLED exists but is not Clipback ($existing); not touching it." >&2
      exit 1
    fi
    rm -rf "$INSTALLED"
  fi
  ditto "$APP" "$INSTALLED"
  "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
  "$LSREGISTER" -f "$INSTALLED"
  echo "Installed: $INSTALLED"
fi
