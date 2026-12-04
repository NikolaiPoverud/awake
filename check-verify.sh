#!/bin/sh
# --verify for the 30 s recovery: drives the real Recorder with an injected failure, no microphone. ~20 s.
set -eu
cd "$(dirname "$0")"
t=$(mktemp -d); app="$t/T.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"; cp ops-glance.py claude-usage.py "$app/Contents/Resources/"
swiftc -O main.swift -o "$app/Contents/MacOS/Awake"; codesign -s - --force "$app" 2>/dev/null
say -o "$t/src.caf" --data-format=LEI16@16000 "Test of the Awake recorder. The meeting starts now."
AWAKE_SELFTEST=segments AWAKE_SELFTEST_SRC="$t/src.caf" AWAKE_SELFTEST_SECS="${SECS:-18}" AWAKE_SELFTEST_DIR="$t/" "$app/Contents/MacOS/Awake"
