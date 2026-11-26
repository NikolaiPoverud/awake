#!/bin/sh
# Rule (26 Nov 2026): Awake records from the mic ONLY when Nikolai presses Record. Fails if any other path can start it.
cd "$(dirname "$0")"
fail() { echo "FAIL: $1"; exit 1; }
calls=$(grep -n 'startFromRecordButton()' main.swift | grep -v 'func startFromRecordButton' | grep -v '^[0-9]*: *//' | grep -v 'check-record.sh')
[ "$(printf '%s\n' "$calls" | grep -c .)" = 1 ] || fail "startFromRecordButton has $(printf '%s\n' "$calls" | grep -c .) callers, want 1: $calls"
printf '%s' "$calls" | grep -q 'Button { rec.on ? rec.stop() : rec.startFromRecordButton() }' || fail "the one caller is not the Record button: $calls"
[ "$(grep -c 'func begin()' main.swift)" = 1 ] && [ "$(grep -c 'self.begin()' main.swift)" = 1 ] && [ "$(grep -c '[^c] begin()' main.swift)" = 0 ] || fail "begin() is called outside startFromRecordButton"
[ "$(grep -c 'AVAudioRecorder(' main.swift)" = 1 ] || fail "more than one AVAudioRecorder"
grep -qE 'AVAudioEngine|AVCaptureSession|inputNode|AudioQueueNewInput|whisper-stream|avfoundation' main.swift && fail "another mic API in main.swift"
grep -qE 'avfoundation|whisper-stream|-f +avf' ~/.claude/bin/transcribe && fail "transcribe CLI can open a capture device"
grep -q 'NSAppleScriptEnabled\|OSAScriptingDefinition' Info.plist && fail "AppleScript hook in Info.plist"
grep -n 'CommandLine.arguments\[1\] ==' main.swift | grep -vE '"--snapshot"|"--card"|"--transcribe"' && fail "a new CLI mode"
grep -q 'u.host == "card"' main.swift || fail "URL handler changed"
echo "OK record starts only from the Record button"
