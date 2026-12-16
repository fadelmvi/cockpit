#!/bin/sh
# Build Cockpit.app, pasang ke /Applications, lalu jalankan ulang.
set -e
cd "$(dirname "$0")"
APP=build/Cockpit.app
rm -rf build && mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/"
swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/Cockpit" main.swift
codesign --force --sign - "$APP"
pkill -x Cockpit || true
rm -rf /Applications/Cockpit.app && cp -R "$APP" /Applications/
open /Applications/Cockpit.app
