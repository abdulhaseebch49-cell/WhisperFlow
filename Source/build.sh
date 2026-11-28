#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
app="WhisperFlow.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
swiftc -target arm64-apple-macos13.0 -O Source/main.swift Source/Reader.swift -o "$app/MacOS/WhisperFlow"
cp Source/Info.plist "$app/Info.plist"
cp Source/{engine.py,prepare.sh,WhisperFlow.icns} "$app/Resources/"
codesign --force --sign - WhisperFlow.app
