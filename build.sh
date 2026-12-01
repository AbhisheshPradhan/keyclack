#!/bin/bash
# Builds KeyClack.app next to this script.
set -euo pipefail
cd "$(dirname "$0")"

APP="KeyClack.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O main.swift \
  -o "$APP/Contents/MacOS/KeyClack" \
  -framework Cocoa -framework AVFoundation -framework ServiceManagement

cp Info.plist "$APP/Contents/Info.plist"

# Bundle the project's sounds folder into the app, if there is one
if [ -d sounds ]; then
  mkdir -p "$APP/Contents/Resources"
  cp -R sounds "$APP/Contents/Resources/sounds"
  echo "Bundled $(find sounds -type f ! -name ".*" | wc -l | tr -d ' ') sound file(s)"
fi
# Sign with a real certificate when there is one. An ad-hoc signature changes on every
# build, so macOS forgets the Accessibility permission after each rebuild; a certificate
# keeps the app's identity (bundle ID + certificate) the same across builds.
IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
  echo "Signed with: $IDENTITY"
else
  codesign --force --sign - "$APP"
  echo "No signing certificate found: signed ad-hoc (Accessibility permission resets on each rebuild)"
fi

echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  # Quit the running copy and wait for it to exit before replacing it; force it after 5 s.
  pkill -x KeyClack || true
  for _ in $(seq 50); do pgrep -x KeyClack >/dev/null || break; sleep 0.1; done
  if pgrep -x KeyClack >/dev/null; then pkill -9 -x KeyClack; sleep 0.2; fi
  rm -rf "/Applications/$APP"
  mv "$APP" /Applications/
  open "/Applications/$APP"
  echo "Installed and opened /Applications/$APP"
else
  echo "To install (replaces any running copy): ./build.sh --install"
fi
