#!/bin/bash
# Builds Eyeline.app into /Applications. Run from the logged-in session so codesign can reach the keychain.
set -euo pipefail
cd "$(dirname "$0")"
app=/Applications/Eyeline.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
if [ ! -f AppIcon.icns ]; then
  tmp=$(mktemp -d); swiftc -o "$tmp/icon" icon.swift && "$tmp/icon" "$tmp/icon.png"
  mkdir "$tmp/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns -o AppIcon.icns "$tmp/AppIcon.iconset"
fi
cp AppIcon.icns "$app/Contents/Resources/"
# The launch agent is copied to ~/Library/LaunchAgents by the app, not registered from the bundle.
rm -rf "$app/Contents/Library"
cp LaunchAgents/net.g27.eyeline.agent.plist "$app/Contents/Resources/"
swiftc -O -o "$app/Contents/MacOS/Eyeline" main.swift
# Ad hoc unless CODESIGN_IDENTITY names a certificate. The old "Apple Development: rockflip@gmail.com"
# certificate was revoked (2026-10-25), and macOS trashes anything signed with it as malware.
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$app"
touch "$app"
echo "built $app"
