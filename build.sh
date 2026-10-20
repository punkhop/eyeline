#!/bin/bash
# Builds Eyeline.app into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"
app=~/Applications/Eyeline.app
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
swiftc -O -o "$app/Contents/MacOS/Eyeline" main.swift
codesign --force --sign "Apple Development: rockflip@gmail.com (P2G39B87HS)" "$app"
echo "built $app"
