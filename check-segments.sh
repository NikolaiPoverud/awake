#!/bin/sh
set -eu
cd "$(dirname "$0")"
for required in '.caf' 'openSegment' 'kAudioHardwarePropertyDefaultInputDevice' 'Awake-record.log' 'joined.caf'; do
    grep -Fq "$required" main.swift || { echo "FAIL: missing $required"; exit 1; }
done
echo "OK recording segment safeguards present"
