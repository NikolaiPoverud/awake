#!/bin/sh
# Rule (28 Nov 2026): Overnight is charger-only, ends at 07:00 Oslo or on unplug, and never holds the display awake.
set -eu
cd "$(dirname "$0")"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
swiftc -O main.swift -o "$t/Awake"
TZ=America/New_York AWAKE_SELFTEST=overnight "$t/Awake"
