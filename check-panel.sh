#!/bin/sh
# Live check: the running Awake panel sits top-centre on a current screen (26 Nov 2026: after a resolution change
# it stayed at the old frame, so the collapsed black notch shape and its orange line showed mid-screen).
cat > /tmp/awake-check-panel.swift <<'SWIFT'
import AppKit
let ws = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
let primaryH = NSScreen.screens[0].frame.height
guard let w = ws.first(where: { $0["kCGWindowOwnerName"] as? String == "Awake" && $0["kCGWindowLayer"] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)) }),
      let b = w["kCGWindowBounds"] as? [String: Any], let x = b["X"] as? Double, let y = b["Y"] as? Double, let wd = b["Width"] as? Double
else { print("FAIL: no Awake panel window"); exit(1) }
let ok = NSScreen.screens.contains { s in abs(primaryH - s.frame.maxY - y) < 1 && abs(s.frame.midX - (x + wd / 2)) < 1 }
print(ok ? "OK panel top-centre at x=\(Int(x)) y=\(Int(y))" : "FAIL: panel at x=\(Int(x)) y=\(Int(y)) is not top-centre on any screen")
exit(ok ? 0 : 1)
SWIFT
swift /tmp/awake-check-panel.swift 2>/dev/null
