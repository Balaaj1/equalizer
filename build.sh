#!/bin/zsh
set -e
cd "$(dirname "$0")"
rm -rf build/Equalizer.app
mkdir -p build/Equalizer.app/Contents/MacOS
swiftc -O -parse-as-library -target arm64-apple-macos14.2 main.swift -o build/Equalizer.app/Contents/MacOS/Equalizer
cp Info.plist build/Equalizer.app/Contents/
codesign --force --sign - build/Equalizer.app
echo "Built build/Equalizer.app"
