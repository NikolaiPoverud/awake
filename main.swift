// Awake: keeps the Mac awake. Lives behind the notch.
// Move the pointer to the notch and the panel drops down. Move away and it hides.
// Turns itself off on battery at 20% or less.
// "With Claude": while a Claude Code session works, the Mac stays awake but the display can sleep and lock.
import AppKit
import SwiftUI
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement
import UniformTypeIdentifiers
import AVFoundation
import CoreAudio

protocol KeyboardBacklight {
    func level() -> Float?
    func set(_ value: Float)
    func autoOn() -> Bool?
    func setAuto(_ on: Bool)
}

// ponytail: private CoreBrightness API, no public keyboard-backlight API on macOS. Ceiling: Apple can rename or remove KeyboardBrightnessClient in any macOS update; then make() returns nil and Overnight simply leaves the keys lit. Also a crash or kill -9 during Overnight leaves the keys at 0 until the user presses the brightness key. Upgrade path: none public; re-probe selectors after each major macOS.
final class CoreBrightnessBacklight: KeyboardBacklight {
    private let client: NSObject
    private let keyboard: UInt64
    private let framework: UnsafeMutableRawPointer
    private static let readLevel = NSSelectorFromString("brightnessForKeyboard:")
    private static let writeLevel = NSSelectorFromString("setBrightness:forKeyboard:")
    private static let readAuto = NSSelectorFromString("isAutoBrightnessEnabledForKeyboard:")
    private static let writeAuto = NSSelectorFromString("enableAutoBrightness:forKeyboard:")

    private init(client: NSObject, keyboard: UInt64, framework: UnsafeMutableRawPointer) {
        self.client = client; self.keyboard = keyboard; self.framework = framework
    }

    static func make() -> CoreBrightnessBacklight? {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) else { return nil }
        var keepFramework = false
        defer { if !keepFramework { dlclose(framework) } }
        guard let type = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        let client = type.init()
        let idsSelector = NSSelectorFromString("copyKeyboardBacklightIDs")
        guard [idsSelector, readLevel, writeLevel, readAuto, writeAuto].allSatisfy({ client.responds(to: $0) }),
              let ids = client.perform(idsSelector)?.takeRetainedValue() as? [NSNumber],
              let keyboard = ids.first else { return nil }
        keepFramework = true // Keep the private framework loaded for the lifetime of its client.
        return CoreBrightnessBacklight(client: client, keyboard: keyboard.uint64Value, framework: framework)
    }

    func level() -> Float? {
        typealias Call = @convention(c) (AnyObject, Selector, UInt64) -> Float
        return unsafeBitCast(client.method(for: Self.readLevel), to: Call.self)(client, Self.readLevel, keyboard)
    }
    func set(_ value: Float) {
        typealias Call = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
        _ = unsafeBitCast(client.method(for: Self.writeLevel), to: Call.self)(client, Self.writeLevel, value, keyboard)
    }
    func autoOn() -> Bool? {
        typealias Call = @convention(c) (AnyObject, Selector, UInt64) -> Bool
        return unsafeBitCast(client.method(for: Self.readAuto), to: Call.self)(client, Self.readAuto, keyboard)
    }
    func setAuto(_ on: Bool) {
        typealias Call = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool
        _ = unsafeBitCast(client.method(for: Self.writeAuto), to: Call.self)(client, Self.writeAuto, on, keyboard)
    }
}

// MARK: - Sleep state

final class Model: ObservableObject {
    static var backlight: KeyboardBacklight? = CoreBrightnessBacklight.make()
    static var onACProvider: () -> Bool = {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMACPowerKey
    }
    @Published private(set) var onAC = false
    @Published private(set) var overnight = false {
        didSet {
            guard overnight != oldValue else { return }
            if overnight {
                guard let client = Self.backlight, let level = client.level(), let auto = client.autoOn() else { return }
                savedBacklight = (client, level, auto)
                client.setAuto(false)
                client.set(0)
            } else {
                restoreBacklight()
            }
        }
    }
    private var savedBacklight: (client: KeyboardBacklight, level: Float, auto: Bool)?

    private func restoreBacklight() {
        guard let saved = savedBacklight else { return }
        savedBacklight = nil
        saved.client.set(saved.level)
        saved.client.setAuto(saved.auto)
    }

    func prepareForTermination() { stop() }
    @Published private(set) var overnightEnded = false
    @Published private(set) var chargerHint = false
    @Published private(set) var isOn = false
    @Published private(set) var minutes: Int?          // nil = indefinitely
    @Published private(set) var endsAt: Date?
    @Published private(set) var battery: Int?          // percent, only while on battery
    @Published var keepDisplay = UserDefaults.standard.object(forKey: "keepDisplay") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepDisplay, forKey: "keepDisplay"); if isOn && !overnight { release(); acquire() } }
    }
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var withClaude = UserDefaults.standard.object(forKey: "withClaude") as? Bool ?? true {
        didSet { UserDefaults.standard.set(withClaude, forKey: "withClaude"); tick() }
    }
    @Published private(set) var claudeHolds = false   // the Claude assertion is active
    private var claudeAssertion: IOPMAssertionID = 0

    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?

    private var powerSource: CFRunLoopSource?

    init(monitorPower: Bool = true) {
        onAC = Self.onACProvider()
        battery = Self.batteryPercentOnBattery()
        guard monitorPower else { return }
        powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let model = Unmanaged<Model>.fromOpaque(context).takeUnretainedValue()
            model.powerChanged() // Source is registered on the main run loop.
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        // Always tick, so the battery reading stays fresh even while off.
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    deinit {
        restoreBacklight()
        timer?.invalidate()
        if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        if claudeAssertion != 0 { IOPMAssertionRelease(claudeAssertion) }
    }

    static func nextOvernightEnd(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Oslo")!
        return calendar.nextDate(after: date, matching: DateComponents(hour: 7, minute: 0, second: 0),
                                 matchingPolicy: .nextTime)!
    }

    func startOvernight() {
        powerChanged()
        overnightEnded = false
        guard onAC else { chargerHint = true; return }
        stop()
        // PreventSystemSleep, not PreventUserIdleSystemSleep: it also holds through a lid close (DarkWake). AC only, as Overnight is.
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventSystemSleep as CFString,
                                       IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Awake Overnight" as CFString, &assertion) != kIOReturnSuccess {
            assertion = 0; NSSound.beep(); return
        }
        endsAt = Self.nextOvernightEnd(after: Date())
        chargerHint = false
        isOn = true
        overnight = true
    }

    func powerChanged() {
        onAC = Self.onACProvider()
        if onAC { chargerHint = false }
        if overnight && !onAC { stop(); overnightEnded = true }
    }

    var batteryLow: Bool { (battery ?? 100) <= 20 }

    func start(minutes: Int?) {
        chargerHint = false
        overnightEnded = false
        battery = Self.batteryPercentOnBattery()
        if batteryLow { NSSound.beep(); return }
        release()
        overnight = false
        acquire()
        guard assertion != 0 else { return }
        self.minutes = minutes
        endsAt = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        isOn = true
    }

    func stop() {
        chargerHint = false
        overnightEnded = false
        overnight = false
        release()
        isOn = false
        minutes = nil
        endsAt = nil
    }

    func toggle() { isOn ? stop() : start(minutes: nil) }

    func toggleLogin() {
        let s = SMAppService.mainApp
        do { try s.status == .enabled ? s.unregister() : s.register() } catch { NSSound.beep() }
        openAtLogin = s.status == .enabled
    }

    private func tick() {
        powerChanged()
        battery = Self.batteryPercentOnBattery()
        updateClaude()
        guard isOn else { return }
        if batteryLow || (endsAt.map { Date() >= $0 } ?? false) { stop() } else { objectWillChange.send() }
    }

    // System sleep only, so the display still sleeps and the screen still locks.
    private func updateClaude() {
        let want = withClaude && !batteryLow && Self.claudeIsWorking()
        if want && claudeAssertion == 0 {
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Awake: Claude is working" as CFString, &claudeAssertion) != kIOReturnSuccess {
                claudeAssertion = 0
            }
        } else if !want && claudeAssertion != 0 {
            IOPMAssertionRelease(claudeAssertion)
            claudeAssertion = 0
        }
        claudeHolds = claudeAssertion != 0
    }

    // True when a Claude Code session reports "busy". The hook ~/.claude/hooks/awake-state.sh writes
    // "<busy|idle> <claude pid>" to ~/.claude/awake/<session> on prompt, tool use, stop and permission waits.
    // ponytail: Esc-interrupt fires no hook, so a busy file older than 30 min without a tool call is ignored.
    // A thinking turn longer than 30 min with no tool call loses its hold. Upgrade path: also read the pid's CPU time.
    static let stateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/awake")

    static func claudeIsWorking() -> Bool {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return false }
        var working = false
        for f in files {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let parts = text.split(separator: " ")
            guard parts.count == 2, let pid = pid_t(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH { try? fm.removeItem(at: f); continue }  // session is gone
            let age = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                .map { Date().timeIntervalSince($0) } ?? .infinity
            if parts[0] == "busy" && age < 30 * 60 { working = true }
        }
        return working
    }

    private func acquire() {
        let type = (keepDisplay ? kIOPMAssertionTypePreventUserIdleDisplaySleep
                                : kIOPMAssertionTypePreventUserIdleSystemSleep) as CFString
        if IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Awake" as CFString, &assertion) != kIOReturnSuccess {
            assertion = 0
            NSSound.beep()
        }
    }

    private func release() {
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }

    // Battery percent while the Mac runs on battery. nil on AC power or with no battery.
    static func batteryPercentOnBattery() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return cur * 100 / max
        }
        return nil
    }

    var statusText: String {
        if overnight { return "Overnight until 07:00" }
        if overnightEnded && !isOn { return "Overnight ended. Charger unplugged" }
        if chargerHint && !isOn { return "Plug in the charger" }
        if !isOn {
            if batteryLow { return "Off. Battery at 20% or less" }
            return claudeHolds ? "Claude is working. Screen can lock" : "Mac sleeps normally"
        }
        guard let end = endsAt else { return "Awake until you turn it off" }
        let mins = max(1, Int(ceil(end.timeIntervalSinceNow / 60)))
        return mins >= 60 ? "\(mins / 60) h \(mins % 60) min left" : "\(mins) min left"
    }
}

// Selftest queries the OS assertion table, not just the model's flags.
extension Model {
    static func checkOvernight() -> Bool {
        final class FakeBacklight: KeyboardBacklight {
            var brightness: Float = 0.6
            var automatic = true
            var writes: [String] = []
            func level() -> Float? { brightness }
            func set(_ value: Float) { brightness = value; writes.append("level") }
            func autoOn() -> Bool? { automatic }
            func setAuto(_ on: Bool) { automatic = on; writes.append("auto") }
        }
        // Inject before constructing any Model; selftests never control the hardware.
        let fake = FakeBacklight()
        backlight = fake
        defer { backlight = nil }
        var passed = true
        func check(_ ok: Bool, _ label: String) { print("\(ok ? "OK" : "FAIL") \(label)"); passed = passed && ok }
        func holdsOvernight() -> Bool? {
            var table: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&table) == kIOReturnSuccess,
                  let entries = table?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return nil }
            return (entries[NSNumber(value: getpid())] ?? []).contains {
                $0[kIOPMAssertionNameKey] as? String == "Awake Overnight"
                    && $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventSystemSleep
            }
        }
        let savedProvider = onACProvider
        defer { onACProvider = savedProvider }
        onACProvider = { true }
        let m = Model(monitorPower: false)
        defer { m.stop() }
        m.startOvernight()
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["-g", "assertions"]
        p.standardOutput = out
        var pmsetOK = false
        do {
            try p.run()
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            let lines = text.split(separator: "\n").filter { $0.contains("Awake Overnight") && $0.contains("pid \(getpid())(") }
            lines.forEach { print($0) }
            pmsetOK = p.terminationStatus == 0 && !lines.isEmpty
        } catch { print("pmset failed: \(error)") }
        check(m.onAC && m.isOn && m.overnight && m.statusText == "Overnight until 07:00"
              && holdsOvernight() == true && pmsetOK, "(a) AC start holds system-sleep assertion, confirmed by IOKit and pmset")
        onACProvider = { false }; m.powerChanged()
        check(!m.onAC && !m.isOn && !m.overnight && m.overnightEnded && m.endsAt == nil
              && m.statusText == "Overnight ended. Charger unplugged" && holdsOvernight() == false,
              "(b) unplug handler releases assertion and shows ended status")
        m.startOvernight()
        check(!m.isOn && !m.overnight && !m.overnightEnded && holdsOvernight() == false
              && m.chargerHint && m.statusText == "Plug in the charger",
              "(c) battery start refused without an assertion")
        let iso = ISO8601DateFormatter()
        for (from, to) in [
            ("2026-11-28T23:30:00+01:00", "2026-11-29T07:00:00+01:00"),
            ("2026-11-29T02:00:00+01:00", "2026-11-29T07:00:00+01:00"),
            ("2026-11-29T07:00:00+01:00", "2026-11-30T07:00:00+01:00"),
            ("2027-03-27T23:00:00+01:00", "2027-03-28T07:00:00+02:00"),
            ("2026-10-24T23:00:00+02:00", "2026-10-25T07:00:00+01:00")
        ] {
            check(nextOvernightEnd(after: iso.date(from: from)!) == iso.date(from: to)!, "(d) \(from) -> \(to)")
        }
        onACProvider = { true }; m.startOvernight()
        // Run the production expiry path with an elapsed deadline.
        m.endsAt = Date.distantPast; m.tick()
        check(!m.isOn && !m.overnight && !m.overnightEnded && holdsOvernight() == false, "deadline releases Overnight")
        m.stop()
        for end in ["07:00", "unplug", "stop", "another choice", "terminate"] {
            fake.writes = []
            onACProvider = { true }
            m.startOvernight()
            let dimmed = fake.brightness == 0 && !fake.automatic
                && fake.writes == ["auto", "level"]
            switch end {
            case "07:00": m.endsAt = Date.distantPast; m.tick()
            case "unplug": onACProvider = { false }; m.powerChanged()
            case "stop": m.stop()
            case "another choice": m.start(minutes: 30)
            default: m.prepareForTermination() // Shared by normal quit and SIGTERM.
            }
            let restored = fake.brightness == 0.6 && fake.automatic
                && fake.writes == ["auto", "level", "level", "auto"]
            m.stop() // Must not restore twice.
            check(dimmed && restored && fake.writes.count == 4, "backlight dims and restores once: \(end)")
        }
        fake.writes = []
        onACProvider = { false }; m.startOvernight(); m.stop()
        check(fake.writes.isEmpty, "battery refusal and stop without a save leave backlight untouched")
        backlight = nil
        onACProvider = { true }; m.startOvernight()
        check(m.overnight && m.isOn, "nil backlight still permits Overnight")
        m.stop()
        return passed
    }
}

// MARK: - Record-first status (board decisions, factory file and cached AIDE health)

struct Glance: Decodable {
    struct Factory: Decodable { let state: String; let label: String; let story: String?; let updated: String?; let file: String }
    struct Decisions: Decodable { let count: Int; let oldest_h: Double? }
    struct Aide: Decodable { let state: String; let label: String; let detail: String; let source: String }
    struct Status: Decodable { let factory: Factory; let decisions: Decisions; let aide: Aide }
    struct Card: Decodable { let id: String; let type: String; let state: String; let summary: String; let does: String
                             let age_h: Double?; let error: String?; let open: String?
                             let source: String?; let source_open: [String]? }
    let board: String; let status: Status?
    let cards: [Card]; let max_cards: Int?; let card_approve: String
}

// The script ships inside the app (build.sh copies it to Resources).
let glanceScript = Bundle.main.path(forResource: "ops-glance", ofType: "py")
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("src/Awake/ops-glance.py").path

// Local read-only Claude usage. Failures remain neutral and never affect the badge.
let usageScript = Bundle.main.path(forResource: "claude-usage", ofType: "py")
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("src/Awake/claude-usage.py").path

final class Usage: ObservableObject {
    @Published private(set) var text = ""
    private var timer: Timer?

    init(monitor: Bool = true) {
        guard monitor else { return }
        refresh()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate() }

    static func load() -> String {
        struct Output: Decodable { let text: String }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [usageScript]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return "" }
        return (try? JSONDecoder().decode(Output.self, from: data).text) ?? ""
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let text = Self.load()
            DispatchQueue.main.async { self?.text = text }
        }
    }

    func loadForSnapshot() { text = Self.load() }
}

final class Ops: ObservableObject {
    @Published private(set) var g: Glance?
    @Published private(set) var error: String?
    var onChange: (() -> Void)?

    static func load() -> (Glance?, String?) {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [glanceScript]
        p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { return (nil, "ops-glance did not start") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (nil, "ops-glance failed: " + (e.split(separator: "\n").last.map(String.init) ?? "exit \(p.terminationStatus)"))
        }
        do { return (try JSONDecoder().decode(Glance.self, from: data), nil) }
        catch { return (nil, "ops-glance: bad JSON") }
    }

    // A failed read shows the error in red, never old numbers as fresh.
    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let (g, e) = Ops.load()
            DispatchQueue.main.async { self.g = g; self.error = e; self.onChange?() }
        }
    }

    func setForSnapshot(_ g: Glance) { self.g = g }

    // Cards remain available to the URL confirmation dialog and --card.
    @Published var cardBusy: Set<String> = []
    @Published var cardMsg: [String: String] = [:]
    @Published var killWhy = ""
    static func killReason(_ why: String) -> String {
        let t = why.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? "no reason given" : t }
    func kill(_ id: String) { let why = Ops.killReason(killWhy); killWhy = ""; card(id, ["--kill", why]) }
    func card(_ id: String, _ args: [String]) {
        guard let path = g?.card_approve, !cardBusy.contains(id) else { NSSound.beep(); return }
        cardBusy.insert(id); cardMsg[id] = args.isEmpty ? "approving..." : args[0] == "--kill" ? "killing..." : "opening..."
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: path); p.arguments = [id] + args
            p.environment = ProcessInfo.processInfo.environment.merging(["CARD_BY": "nikolai (Awake click)"]) { $1 }
            p.standardOutput = out; p.standardError = out
            var msg = "did not start"
            if (try? p.run()) != nil {
                let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                msg = String(data: d, encoding: .utf8)?.split(separator: "\n").last.map(String.init) ?? "exit \(p.terminationStatus)"
            }
            DispatchQueue.main.async { self.cardBusy.remove(id); self.cardMsg[id] = msg; self.refresh() }
        }
    }

    enum Alert { case none, orange, red }
    var alert: Alert {
        if error != nil { return .red }
        guard let status = g?.status else { return .none }
        if status.factory.state == "stopped" { return .red }
        if status.decisions.count > 0 || status.aide.state == "problem" { return .orange }
        return .none
    }
}

// Opens a file as text. A script is never run by a click.
func openText(_ path: String?) {
    guard let path, FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-t", path]
    try? p.run()
}

// MARK: - Transcribe (26 Nov 2026): runs ~/.claude/bin/transcribe on a file he drops or picks.
// Transcription accepts files only; microphone capture belongs exclusively to the Record button below.

final class Transcriber: ObservableObject {
    static let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/bin/transcribe").path
    @Published private(set) var running = false
    @Published private(set) var pct = 0
    @Published private(set) var phase = ""
    @Published private(set) var file: String?
    @Published private(set) var outputs: [String] = []   // .txt .srt .json
    @Published private(set) var error: String?
    @Published var speakers = UserDefaults.standard.bool(forKey: "txSpeakers") { didSet { UserDefaults.standard.set(speakers, forKey: "txSpeakers") } }
    @Published var lang = UserDefaults.standard.string(forKey: "txLang") ?? "auto" { didSet { UserDefaults.standard.set(lang, forKey: "txLang") } }
    @Published var dropping = false
    var onChange: (() -> Void)?

    func run(_ path: String, speakersOverride: Bool? = nil, langOverride: String? = nil) {
        guard !running, FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
        running = true; pct = 0; phase = "starting"; file = path; outputs = []; error = nil; onChange?()
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: Transcriber.cli)
        p.arguments = [path, "--lang", langOverride ?? lang] + ((speakersOverride ?? speakers) ? ["--speakers"] : [])
        // A GUI app gets a bare PATH; whisper-cli and ffmpeg live in Homebrew.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        p.standardOutput = out; p.standardError = err
        var tail = ""
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let s = String(data: h.availableData, encoding: .utf8), !s.isEmpty else { return }
            for line in s.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 2)
                if parts.count >= 2, parts[0] == "PROGRESS", let n = Int(parts[1]) {
                    let ph = parts.count > 2 ? String(parts[2]) : ""
                    DispatchQueue.main.async { self?.pct = n; self?.phase = ph }
                } else { tail = String(line) }
            }
        }
        p.terminationHandler = { [weak self] p in
            err.fileHandleForReading.readabilityHandler = nil
            let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = false
                if p.terminationStatus == 0 { self.outputs = o.split(separator: "\n").map(String.init) }
                else { self.error = tail.isEmpty ? "transcribe exit \(p.terminationStatus)" : tail }
                self.onChange?()
            }
        }
        do { try p.run() } catch { running = false; self.error = "transcribe did not start: \(Transcriber.cli)"; onChange?() }
    }

    func pick() {
        let o = NSOpenPanel()
        o.allowedContentTypes = [.audiovisualContent]
        o.message = "Pick an audio or video file. It is transcribed on this Mac."
        NSApp.activate(ignoringOtherApps: true)
        if o.runModal() == .OK, let u = o.url { run(u.path) }
    }

    func reveal() { if let t = outputs.first { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: t)]) } }
    func copyText() {
        guard let t = outputs.first, let s = try? String(contentsOfFile: t, encoding: .utf8) else { NSSound.beep(); return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
        phase = "copied to clipboard"
    }

    // Drop of a Finder file on the open panel.
    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let pr = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
        _ = pr.loadObject(ofClass: URL.self) { u, _ in
            if let u, u.isFileURL { DispatchQueue.main.async { self.run(u.path) } }
        }
        return true
    }

    var statusLine: String? {
        let name = file.map { ($0 as NSString).lastPathComponent } ?? ""
        if running { return "\(pct)% \(phase) · \(name)" }
        if let error { return "Failed: " + error }
        if !outputs.isEmpty { return phase.hasPrefix("done") || phase == "copied to clipboard" ? "\(name): \(phase)" : "\(name): done" }
        return nil
    }
}

// MARK: - Record (26 Nov 2026, "no its for transcribing meetings in person")
// Rule: Awake records from the microphone ONLY when Nikolai presses Record in the panel. No CLI flag, no URL, no timer,
// no agent and no AppleScript can start it. check-record.sh fails if startFromRecordButton() gets a second caller.
// Stops on Stop, on sleep, on screen lock, and on quit; rolls over hourly. The file goes to ~/Documents/Meetings, which is OneDrive Dev/Meetings.

final class Recorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    static let cap: TimeInterval = 3600
    static var dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Meetings")
    @Published private(set) var on = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels = Array(repeating: Float(-50), count: 20)
    @Published private(set) var note: String?
    private var rec: AVAudioRecorder?
    private var tick: Timer?
    private var hold: IOPMAssertionID = 0
    private var userStopped = true
    private var segments: [URL] = []
    private var sessionStem = ""
    private var segmentNumber = 0
    private var elapsedBase: TimeInterval = 0
    private var sessionID = UUID()
    private var routeListener: AudioObjectPropertyListenerBlock?
    private static let routeProperties: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices
    ]
    var recorderFactory: (URL, [String: Any]) throws -> AVAudioRecorder = { try AVAudioRecorder(url: $0, settings: $1) }   // test seam: no mic
    private(set) var segmentOpenTimes: [Date] = []
    var onChange: (() -> Void)?
    var onFinished: ((URL) -> Void)?   // runs transcribe on the file

    override init() {
        super.init()
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.stop("sleep") }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.stop("lock") }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.stop("quit") }
    }

    // The only way to start. Called from the Record button and nowhere else (check-record.sh).
    func startFromRecordButton() {
        guard !on else { return }
        AVCaptureDevice.requestAccess(for: .audio) { ok in   // macOS asks once, on the first press
            DispatchQueue.main.async {
                guard ok else { self.note = "Microphone access denied. System Settings > Privacy > Microphone > Awake"; self.onChange?(); return }
                self.begin()
            }
        }
    }

    private func begin() {
        guard !on else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"
        sessionStem = f.string(from: Date())
        sessionID = UUID(); segmentNumber = 0; segments = []; elapsedBase = 0
        userStopped = false; on = true; elapsed = 0; note = nil
        levels = Array(repeating: -50, count: 20)
        log("recording started device=\(defaultInputName())")
        observeRoutes()
        openSegment()
        // An idle display sleep or auto-lock would stop a long meeting, so the screen stays on while recording.
        // A lock or sleep he triggers himself still stops it.
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Awake: recording a meeting" as CFString, &hold) != kIOReturnSuccess { hold = 0 }
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.on, !self.userStopped else { return }
            guard let r = self.rec else { self.openSegment(); return }
            if !r.isRecording {
                self.recover(r, reason: "tick isRecording=false ok=unknown")
                return
            }
            r.updateMeters()
            self.levels.removeFirst(); self.levels.append(r.averagePower(forChannel: 0))
            self.elapsed = max(self.elapsed, self.elapsedBase + r.currentTime)
            self.onChange?()
        }
        onChange?()
    }

    // The only recorder constructor. Failure leaves the session on; the next tick retries.
    private func openSegment() {
        guard on, !userStopped, rec == nil else { return }
        do {
            try FileManager.default.createDirectory(at: Recorder.dir, withIntermediateDirectories: true)
            var url: URL
            repeat {
                segmentNumber += 1
                let suffix = segmentNumber == 1 ? "" : "-p\(segmentNumber)"
                url = Recorder.dir.appendingPathComponent(sessionStem + suffix + ".caf")
            } while FileManager.default.fileExists(atPath: url.path)
            // PCM survives a route failure without needing an AAC container index at the end.
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            segments.append(url) // Keep even a failed segment; never delete captured audio.
            let r = try recorderFactory(url, settings)
            r.delegate = self; r.isMeteringEnabled = true
            guard r.record(forDuration: Recorder.cap) else {
                r.delegate = nil; r.stop()
                note = "Recording unavailable; retrying every second"
                log("segment start failed file=\(url.path) device=\(defaultInputName())")
                onChange?(); return
            }
            rec = r; note = nil; segmentOpenTimes.append(Date())
            log("segment start file=\(url.path) device=\(defaultInputName())")
        } catch {
            note = "Recording unavailable; retrying every second"
            log("segment open failed error=\(error) device=\(defaultInputName())")
        }
        onChange?()
    }

    private func closeSegment() {
        guard let r = rec else { return }
        let duration = max(r.currentTime, elapsed - elapsedBase)
        // Detach before stop: a late callback from this segment must not close its replacement.
        r.delegate = nil; r.stop(); rec = nil
        var savedDuration = duration
        if let file = try? AVAudioFile(forReading: r.url) {
            savedDuration = max(savedDuration, Double(file.length) / file.processingFormat.sampleRate)
        }
        elapsedBase += savedDuration; elapsed = elapsedBase
    }

    private func recover(_ r: AVAudioRecorder, reason: String) {
        guard on, !userStopped, rec === r else { return }
        log("recorder died \(reason) file=\(r.url.path) device=\(defaultInputName())")
        closeSegment()
        openSegment()
    }

    func stop(_ why: String = "stop") {
        guard on, !userStopped else { return }
        userStopped = true
        log("stop requested reason=\(why)")
        removeRouteListeners()
        tick?.invalidate(); tick = nil
        // stop() synchronously finalizes the last file, including on quit; no delegate is required.
        closeSegment()
        if hold != 0 { IOPMAssertionRelease(hold); hold = 0 }
        on = false; note = why == "stop" ? nil : "Stopped: \(why)"
        onChange?()
        let segs = segments
        // Quit must join before the process exits. Any other stop joins off the main thread so the UI does not freeze.
        if why == "quit" {
            if let result = joinSegments(segs) { onFinished?(result) }
        } else {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, let result = self.joinSegments(segs) else { return }
                DispatchQueue.main.async { self.onFinished?(result) }
            }
        }
    }

    func audioRecorderDidFinishRecording(_ r: AVAudioRecorder, successfully ok: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.recover(r, reason: "didFinish ok=\(ok)")
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ r: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            self?.recover(r, reason: "encodeError ok=unknown error=\(String(describing: error))")
        }
    }

    private func defaultInputName() -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            &size, &device) == noErr, device != 0 else { return "unavailable" }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let name else { return "unknown" }
        return name.takeRetainedValue() as String
    }

    private func observeRoutes() {
        let id = sessionID
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleRouteChange(id) }
        routeListener = listener
        for property in Self.routeProperties {
            var address = AudioObjectPropertyAddress(mSelector: property,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            if status != noErr { log("route listener add failed property=\(property) status=\(status)") }
        }
    }


    private func handleRouteChange(_ id: UUID) {
        guard on, !userStopped, sessionID == id else { return }
        log("route change device=\(defaultInputName())")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.on, !self.userStopped, self.sessionID == id else { return }
            if let r = self.rec, !r.isRecording {
                self.recover(r, reason: "route change isRecording=false ok=unknown")
            } else if self.rec == nil { self.openSegment() }
        }
    }

    // Test seams for --verify (AWAKE_SELFTEST=segments). Same code paths as the app, no microphone.
    func testBegin() { begin() }
    func testRouteChange() { handleRouteChange(sessionID) }

    private func removeRouteListeners() {

        guard let listener = routeListener else { return }
        for property in Self.routeProperties {
            var address = AudioObjectPropertyAddress(mSelector: property,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            if status != noErr { log("route listener remove failed property=\(property) status=\(status)") }
        }
        routeListener = nil
    }

    private func log(_ message: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Awake-record.log")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return }
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8))
        } catch { NSLog("Awake record log failed: %@", String(describing: error)) }
    }

    private func joinSegments(_ segments: [URL]) -> URL? {
        guard let first = segments.first else { log("join result: no segments"); return nil }
        let joined = first.deletingPathExtension().appendingPathExtension("joined.caf")
        var output: AVAudioFile?
        var usable: [URL] = []
        var frames: AVAudioFramePosition = 0
        do {
            for url in segments {
                let input: AVAudioFile
                do { input = try AVAudioFile(forReading: url) }
                catch { log("join skip unreadable file=\(url.path) error=\(error)"); continue }
                guard input.length > 0 else { log("join skip empty file=\(url.path)"); continue }
                if output == nil {
                    output = try AVAudioFile(forWriting: joined, settings: input.fileFormat.settings,
                        commonFormat: input.processingFormat.commonFormat, interleaved: input.processingFormat.isInterleaved)
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16384) else {
                    log("join skip buffer allocation file=\(url.path)"); continue
                }
                var copied: AVAudioFramePosition = 0
                while input.framePosition < input.length {
                    // A damaged tail must not discard frames already copied, or any later segment.
                    do { try input.read(into: buffer) }
                    catch { log("join damaged tail file=\(url.path) copied=\(copied) error=\(error)"); break }
                    guard buffer.frameLength > 0 else { break }
                    try output?.write(from: buffer)
                    copied += AVAudioFramePosition(buffer.frameLength)
                }
                if copied > 0 { usable.append(url); frames += copied }
            }
            output = nil // Finalize the joined file before transcription opens it.
            let result = usable.count == 1 ? usable[0] : (frames > 0 ? joined : first)
            log("join result file=\(result.path) usable=\(usable.count)/\(segments.count) frames=\(frames)")
            return result
        } catch {
            output = nil
            log("join result failed error=\(error); fallback=\(first.path)")
            return first
        }
    }

    var heroClock: String { let s = Int(elapsed); return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
    var clock: String { let s = Int(elapsed); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60) }
}

// MARK: - Notch panel

final class Hover: ObservableObject {
    @Published var openH: CGFloat = 176
    @Published var expanded = false
    @Published var notch = CGSize(width: 200, height: 32)
    @Published var hasNotch = false
}

let openW: CGFloat = 480
let statusHeight: CGFloat = 72
let usageHeight: CGFloat = 22
let rowH: CGFloat = 20
// Same content geometry for the live panel and --snapshot, including the optional note.
func panelHeight(_ notch: CGFloat, _ tx: Transcriber, _ rec: Recorder) -> CGFloat {
    max(notch, 12) + 8 + statusHeight + usageHeight + 130 + 26
        + (tx.statusLine == nil && rec.note == nil ? 0 : rowH) + 29 + 34 + 12 + 22 + 20
}

struct NotchView: View {
    @ObservedObject var m: Model
    @ObservedObject var h: Hover
    @ObservedObject var ops: Ops
    @ObservedObject var usage: Usage
    @ObservedObject var tx: Transcriber
    @ObservedObject var rec: Recorder
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    var body: some View {
        let w = h.expanded ? openW : h.notch.width
        let ht = h.expanded ? h.openH : h.notch.height
        let shape = UnevenRoundedRectangle(bottomLeadingRadius: h.expanded ? 26 : 10,
                                           bottomTrailingRadius: h.expanded ? 26 : 10, style: .continuous)
        // The content is clipped to the black shape, so it can never show without its background.
        ZStack(alignment: .top) {
            Color.black
            if h.expanded {
                content
                    .frame(width: openW - 40)
                    .padding(.top, max(h.notch.height, 12) + 8)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.08)),
                        removal: .opacity.animation(.easeIn(duration: 0.12))))
            }
        }
        .frame(width: w, height: ht, alignment: .top)
        .clipShape(shape)
        .overlay(alignment: .top) {
            // A thin line under the collapsed notch. Static, so reduce motion needs nothing.
            if !h.expanded, h.hasNotch, ops.alert != .none {
                Capsule().fill(ops.alert == .red ? Color.red : Color.orange).opacity(0.85)
                    .frame(width: h.notch.width * 0.7, height: 2).offset(y: h.notch.height + 1)
            }
        }
        .shadow(color: .black.opacity(h.expanded ? 0.35 : 0), radius: 16, y: 6)
        .opacity(h.expanded || h.hasNotch ? 1 : 0)
        .overlay(alignment: .top) {
            // Always visible while recording, also on a Mac without a notch: red dot + timer under the notch.
            if !h.expanded && rec.on {
                HStack(spacing: 5) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    Text(rec.clock).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                }.padding(.horizontal, 8).frame(height: 18).background(Capsule().fill(Color.black))
                    .offset(y: h.notch.height + 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .frame(width: openW + 20, height: h.openH + 20, alignment: .top)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.82), value: h.expanded)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: m.isOn)
        .onDrop(of: [.fileURL], isTargeted: $tx.dropping) { tx.drop($0) }
        .preferredColorScheme(.dark)
    }

    func statusCell(_ key: String, _ value: String, _ sub: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(key).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                Text(sub.isEmpty ? " " : sub).font(.system(size: 11)).foregroundStyle(.secondary)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11).frame(width: (openW - 42) / 3, height: statusHeight)
                .background(Color(red: 13 / 255, green: 13 / 255, blue: 15 / 255))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(sub)
    }

    var statusView: some View {
        Group {
            if let error = ops.error {
                Text(error).font(.system(size: 12)).foregroundStyle(.red).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let g = ops.g, let status = g.status {
                let f = status.factory, d = status.decisions, a = status.aide
                HStack(spacing: 1) {
                    statusCell("Factory", f.label, f.story.map { "on \($0)" } ?? "",
                               f.state == "stopped" ? .red : f.state == "running" ? .green : .white) { openText(f.file) }
                    statusCell("Decisions", d.count > 0 ? "\(d.count) open" : "None", decisionAge(d.oldest_h),
                               d.count > 0 ? Color(nsColor: .systemYellow) : .green) { openText(g.board) }
                    statusCell("AIDE", a.label, a.detail,
                               a.state == "ready" ? .green : a.state == "problem" ? Color(nsColor: .systemYellow) : .white) {
                        NSWorkspace.shared.open(URL(string: "https://delightful-ground-066cd3703.8.azurestaticapps.net")!)
                    }
                }.background(Color.white.opacity(0.15)).clipShape(RoundedRectangle(cornerRadius: 12))
            } else if ops.g != nil {
                Text("No ops data").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Reading status...").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.frame(height: statusHeight)
    }

    func decisionAge(_ hours: Double?) -> String {
        guard let hours else { return "" }
        let age = hours < 1 ? "\(max(1, Int(hours * 60))) m" : hours > 48 ? "\(Int(hours / 24)) d" : "\(Int(hours)) h"
        return "oldest " + age
    }

    var recordHero: some View {
        HStack(spacing: 20) {
            Button { rec.on ? rec.stop() : rec.startFromRecordButton() } label: {
                ZStack {
                    Circle().fill(rec.on ? Color.red : Color.white.opacity(0.12))
                    if rec.on {
                        Circle().stroke(Color.red.opacity(0.22), lineWidth: 6).padding(-3)
                        Circle().stroke(Color.red.opacity(0.08), lineWidth: 6).padding(-9)
                        RoundedRectangle(cornerRadius: 6).fill(.white).frame(width: 26, height: 26)
                    } else {
                        Circle().stroke(Color.red, lineWidth: 2)
                        Circle().fill(Color.red).frame(width: 30, height: 30)
                    }
                }.frame(width: 92, height: 92)
            }.buttonStyle(.plain).disabled(tx.running && !rec.on)
                .accessibilityLabel(rec.on ? "Stop" : "Record")
                .help(rec.on ? "Stops and transcribes with speakers" : "Records from the microphone until Stop; stops on sleep or lock. Saves to OneDrive Dev/Meetings. Tell people before you record.")
            VStack(alignment: .leading, spacing: rec.on ? 5 : 8) {
                if rec.on {
                    Text("● Recording from the mic").font(.system(size: 12, weight: .semibold)).foregroundStyle(.red)
                    Text(rec.heroClock).font(.system(size: 40, weight: .light).monospacedDigit()).fixedSize()
                    HStack(spacing: 2) {
                        ForEach(rec.levels.indices, id: \.self) { index in
                            Capsule().fill(Color.white.opacity(0.75)).frame(width: 3,
                                height: CGFloat(3 + (min(0, max(-50, rec.levels[index])) + 50) / 50 * 19))
                        }
                    }.frame(height: 22)
                    Text("Stop saves to OneDrive Dev/Meetings and transcribes with speakers.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Record").font(.system(size: 20, weight: .semibold))
                    Text("Records from the mic until Stop. Stops on sleep or lock. Saves to OneDrive Dev/Meetings.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Text("Tell people before you record.")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.orange)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 4).frame(height: 130)
    }

    var txView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button(tx.dropping ? "Drop file" : "Transcribe file", action: tx.pick)
                    .font(.system(size: 11, weight: .semibold)).padding(.horizontal, 8).frame(height: 22)
                    .background(Capsule().fill(tx.dropping ? Color.orange : Color.white.opacity(0.12)))
                    .foregroundStyle(tx.dropping ? .black : .white)
                    .disabled(tx.running).help("Pick an audio or video file, or drop one on the panel.")
                if !tx.outputs.isEmpty && !tx.running {
                    Button("Copy", action: tx.copyText).help("Copies the transcript text")
                    Button("Finder", action: tx.reveal).help("Shows the transcript files in Finder")
                }
                if tx.running { ProgressView(value: Double(tx.pct), total: 100).frame(width: 36) }
                Spacer(minLength: 0)
                pill("Speakers", tx.speakers) { tx.speakers.toggle() }
                Button { tx.lang = ["auto": "no", "no": "en", "en": "auto"][tx.lang] ?? "auto" } label: {
                    Text("Lang: \(tx.lang)").foregroundStyle(.secondary)
                }.help("auto, no or en. Click to change.")
            }.font(.system(size: 10)).buttonStyle(.plain).frame(height: 26)
            if let note = rec.note ?? tx.statusLine {
                Text(note).font(.system(size: 10)).foregroundStyle(tx.error != nil ? Color.red : .secondary)
                    .lineLimit(1).truncationMode(.middle).frame(height: rowH).help(tx.file ?? "")
            }
        }
    }

    var awakeRow: some View {
        HStack(spacing: 6) {
            Button(action: m.toggle) {
                Image(systemName: m.isOn ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(m.isOn ? .black : .white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(m.isOn ? Color.orange : Color.white.opacity(0.12)))
            }.buttonStyle(.plain).help(m.isOn ? "Turn off" : "Keep awake")
            VStack(alignment: .leading, spacing: 2) {
                Text(m.isOn ? "Awake" : m.claudeHolds ? "Awake with Claude" : "Off")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(m.statusText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }.frame(maxWidth: .infinity, alignment: .leading).help(m.statusText)
            HStack(spacing: 0) {
                ForEach([(nil, "∞"), (15, "15m"), (30, "30m"), (60, "1h"), (120, "2h"), (240, "4h")], id: \.1) { mins, label in
                    let selected = m.isOn && !m.overnight && m.minutes == mins
                    Button { m.start(minutes: mins) } label: {
                        Text(label).font(.system(size: 11, weight: .medium)).frame(width: 28, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.orange : .clear))
                            .foregroundStyle(selected ? .black : .secondary)
                    }.buttonStyle(.plain)
                }
                Button(action: m.startOvernight) {
                    Image(systemName: "moon.fill").font(.system(size: 11, weight: .medium))
                        .frame(width: 28, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(m.isOn && m.overnight ? Color.orange : .clear))
                        .foregroundStyle(m.isOn && m.overnight ? .black : .secondary)
                }.buttonStyle(.plain).opacity(m.onAC ? 1 : 0.35)
                    .help(m.onAC ? "Overnight until 07:00" : "Plug in the charger")
                    .accessibilityLabel("Overnight")
            }.padding(2).background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
        }.frame(height: 34)
    }

    var content: some View {
        VStack(spacing: 0) {
            statusView
            HStack(spacing: 8) {
                Text("Claude").foregroundStyle(.secondary)
                Text(usage.text.isEmpty ? "No usage data" : usage.text)
                    .monospacedDigit().foregroundStyle(usage.text.isEmpty ? Color.secondary : Color.white)
                Spacer(minLength: 0)
            }.font(.system(size: 12)).lineLimit(1).frame(height: usageHeight)
            recordHero
            txView
            Divider().overlay(Color.white.opacity(0.15)).frame(height: 1).padding(.vertical, 14)
            awakeRow
            HStack(spacing: 8) {
                pill("With Claude", m.withClaude) { m.withClaude.toggle() }
                pill("Display on", m.keepDisplay) { m.keepDisplay.toggle() }
                pill("At login", m.openAtLogin) { m.toggleLogin() }
                if let battery = m.battery {
                    Text("\(battery)%").font(.system(size: 11)).foregroundStyle(battery <= 20 ? .red : .secondary)
                }
                Spacer(minLength: 0)
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
            }.frame(height: 22).padding(.top, 12)
        }.padding(.bottom, 20)
    }

    func pill(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11)).foregroundStyle(on ? .white : .secondary)
        }
        .buttonStyle(.plain)
    }
}

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class App: NSObject, NSApplicationDelegate {
    let model = Model()
    let hover = Hover()
    let ops = Ops()
    let usage = Usage()
    let tx = Transcriber()
    let rec = Recorder()
    private var terminationSignal: DispatchSourceSignal?
    var opsTimer: Timer?
    var panel: Panel!
    var screen: NSScreen?
    var placedFor = NSRect.zero        // the screen frame the panel was last placed for
    var closeWork: DispatchWorkItem?
    var dwellStart: Date?
    var pinUntil = Date.distantPast    // a menu-bar click keeps the panel open 8 s, so the pointer can travel to it

    // The menu-bar item is visible only during microphone recording. A click opens the panel.
    lazy var statusItem: NSStatusItem = {
        let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        s.isVisible = false
        s.button?.target = self; s.button?.action = #selector(badgeClick)
        return s
    }()
    @objc func badgeClick() { pinUntil = Date().addingTimeInterval(8); setExpanded(true, why: "menubar-recording") }
    func updateBadge() {
        statusItem.isVisible = rec.on
        guard rec.on else { return }
        statusItem.button?.attributedTitle = NSAttributedString(string: " ● REC \(rec.clock) ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.systemRed])
        statusItem.button?.toolTip = "Awake is recording. Click to open the panel and press Stop."
    }

    // awake://card/<id>/approve|kill (the Approve / Kill links in the Morning 1-1 page). A link never acts on its own:
    // Awake shows the card and asks once; only his click in that dialog runs card-approve (any web page could open the link).
    func application(_: NSApplication, open urls: [URL]) {
        for u in urls where u.scheme == "awake" && u.host == "card" {
            let p = u.pathComponents.filter { $0 != "/" }
            guard p.count == 2, p[0].range(of: #"^B\d+$"#, options: .regularExpression) != nil, ["approve", "kill"].contains(p[1]) else { NSSound.beep(); continue }
            let id = p[0], kill = p[1] == "kill"
            let c = ops.g?.cards.first { $0.id == id }
            let a = NSAlert()
            a.messageText = (kill ? "Kill " : "Approve ") + id + "?"
            a.informativeText = (c.map { $0.summary + "\n\nApprove runs: " + $0.does } ?? "This card is not open any more.")
            if c == nil { a.runModal(); continue }
            let why = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24)); why.placeholderString = "why (optional)"
            if kill { a.accessoryView = why }
            a.addButton(withTitle: kill ? "Kill" : "Approve"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { ops.card(id, kill ? ["--kill", Ops.killReason(why.stringValue)] : []) }
        }
    }

    func applicationWillTerminate(_: Notification) { model.prepareForTermination() }

    func applicationDidFinishLaunching(_: Notification) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.model.prepareForTermination()
            exit(0)
        }
        terminationSignal = source
        source.resume()
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: NotchView(m: model, h: hover, ops: ops, usage: usage, tx: tx, rec: rec))
        ops.onChange = { [weak self] in self?.resize(); self?.updateBadge() }
        tx.onChange = { [weak self] in self?.resize() }
        rec.onChange = { [weak self] in self?.resize(); self?.updateBadge() }
        rec.onFinished = { [weak self] u in self?.tx.run(u.path, speakersOverride: true, langOverride: "auto") }
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            guard let self, !self.hover.expanded else { return }
            let p = NSEvent.mouseLocation
            if let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }) {
                if NSMouseInRect(p, self.hotRect(s.frame), false) { self.setExpanded(true, why: "click") }
            }
        }
        ops.refresh()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.ops.refresh() }  // keeps the collapsed tint fresh
        place(on: NSScreen.main ?? NSScreen.screens[0])
        panel.orderFrontRegardless()

        // ponytail: polls the pointer at 20 Hz. Event monitors miss moves once the panel is key.
        // Upgrade path: a CGEventTap, which needs Accessibility permission.
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.track() }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            // A resolution or display change can leave self.screen stale (old frame), so pick a live screen.
            // track() also re-places when the live frame differs from placedFor (26 Nov: panel stuck mid-screen).
            self?.place(on: NSScreen.main ?? NSScreen.screens[0])
        }
    }

    func place(on s: NSScreen) {
        screen = s
        placedFor = s.frame
        let left = s.auxiliaryTopLeftArea?.width ?? 0, right = s.auxiliaryTopRightArea?.width ?? 0
        hover.hasNotch = s.safeAreaInsets.top > 0 && left > 0
        hover.notch = hover.hasNotch ? CGSize(width: s.frame.width - left - right, height: s.safeAreaInsets.top)
                                     : CGSize(width: 200, height: 0)
        hover.openH = panelHeight(hover.notch.height, tx, rec)
        let f = s.frame
        panel.setFrame(NSRect(x: f.midX - (openW + 20) / 2, y: f.maxY - (hover.openH + 20),
                              width: openW + 20, height: hover.openH + 20), display: true)
    }

    // Fit the fixed status/record controls plus the optional transcription note.
    func resize() {
        hover.openH = panelHeight(hover.notch.height, tx, rec)
        place(on: screen ?? NSScreen.main ?? NSScreen.screens[0])
    }

    // The notch width plus 40 px each side, and the top 8 px of the screen under the notch.
    func hotRect(_ f: NSRect) -> NSRect {
        let w = hover.notch.width + 80, h = max(hover.notch.height, 4) + 8
        return NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h + 1)
    }

    func track() {
        let p = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }) else { return }
        let f = s.frame
        if hover.expanded {
            let open = NSRect(x: f.midX - openW / 2 - 16, y: f.maxY - hover.openH - 16,
                              width: openW + 32, height: hover.openH + 16)
            // Stays open while the pointer is over the notch zone or the panel. Closes 300 ms after it leaves both.
            if NSMouseInRect(p, open, false) { pinUntil = .distantPast }   // reached the panel: normal hover rules from here
            if NSMouseInRect(p, open, false) || NSMouseInRect(p, hotRect(f), false) || Date() < pinUntil { closeWork?.cancel(); closeWork = nil }
            else if closeWork == nil {
                let w = DispatchWorkItem { [weak self] in self?.setExpanded(false) }
                closeWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
            }
        } else {
            if s != screen || s.frame != placedFor { place(on: s) }
            let hot = hotRect(f)
            // Opens only after the pointer rests 300 ms in the notch zone. A pass-through never opens it. A click is the second trigger.
            if NSMouseInRect(p, hot, false) {
                let t0 = dwellStart ?? Date()
                dwellStart = t0
                if Date().timeIntervalSince(t0) >= 0.3 { setExpanded(true, why: "rest-300ms") }
            } else { dwellStart = nil }
        }
    }

    // Every open is logged with its trigger: ~/Library/Logs/Awake-opens.log. The panel opens for no other reason.
    func logOpen(_ why: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) open \(why)\n"
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Awake-opens.log")
        if let h = try? FileHandle(forWritingTo: f) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: f) }
    }

    func setExpanded(_ on: Bool, why: String = "") {
        dwellStart = nil; closeWork?.cancel(); closeWork = nil
        guard hover.expanded != on else { return }
        if on { logOpen(why) }
        hover.expanded = on
        panel.ignoresMouseEvents = !on
        opsTimer?.invalidate(); opsTimer = nil
        if on {
            ops.refresh()
            opsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.ops.refresh() }
        }
    }
}


// Fake recorder: writes speech/tone frames from a file in real time instead of opening the microphone.
final class FakeRecorder: AVAudioRecorder {
    static var source: [Int16] = []
    static var cursor = 0
    static var created: [FakeRecorder] = []
    private var out: AVAudioFile?
    private var timer: Timer?
    private var live = false
    private(set) var written: AVAudioFramePosition = 0
    override var isRecording: Bool { live }
    override var currentTime: TimeInterval { Double(written) / 16000 }
    override func record(forDuration duration: TimeInterval) -> Bool {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let f = try? AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatInt16, interleaved: true) else { return false }
        out = f; live = true; FakeRecorder.created.append(self)
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.live, let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600) else { return }
            b.frameLength = 1600
            let p = b.int16ChannelData![0]
            for i in 0..<1600 { p[i] = FakeRecorder.source[FakeRecorder.cursor % FakeRecorder.source.count]; FakeRecorder.cursor += 1 }
            try? self.out?.write(from: b); self.written += 1600
        }
        return true
    }
    override func stop() { live = false; timer?.invalidate(); timer = nil; out = nil }
    override func updateMeters() {}
    override func averagePower(forChannel channelNumber: Int) -> Float { -20 }
    // Injected failure: recorder dies with ok=false, like a lost input device.
    func fail(silently: Bool) {
        live = false; timer?.invalidate(); timer = nil; out = nil
        if !silently { delegate?.audioRecorderDidFinishRecording?(self, successfully: false) }
    }
}

// Awake with AWAKE_SELFTEST=segments AWAKE_SELFTEST_SRC=<16k mono int16 caf/wav> AWAKE_SELFTEST_SECS=90: --verify for the 30 s recovery.
if ProcessInfo.processInfo.environment["AWAKE_SELFTEST"] == "segments" {
    setvbuf(stdout, nil, _IONBF, 0)
    let env = ProcessInfo.processInfo.environment
    let secs = Double(env["AWAKE_SELFTEST_SECS"] ?? "90") ?? 90
    let src = try! AVAudioFile(forReading: URL(fileURLWithPath: env["AWAKE_SELFTEST_SRC"]!), commonFormat: .pcmFormatInt16, interleaved: true)
    let sb = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: AVAudioFrameCount(src.length))!
    try! src.read(into: sb)
    FakeRecorder.source = Array(UnsafeBufferPointer(start: sb.int16ChannelData![0], count: Int(sb.frameLength)))
    Recorder.dir = URL(fileURLWithPath: env["AWAKE_SELFTEST_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("awake-selftest")
    let rec = Recorder()
    var failures: [String] = []
    func check(_ ok: Bool, _ msg: String) { print(ok ? "PASS" : "FAIL", msg); if !ok { failures.append(msg) } }
    rec.recorderFactory = { url, settings in
        let r = try FakeRecorder(url: url, settings: settings)
        return r
    }
    var joinedURL: URL?
    rec.onFinished = { joinedURL = $0 }
    let t0 = Date()
    rec.testBegin()
    func opens() -> Int { rec.segmentOpenTimes.count }
    func at(_ t: Double, _ f: @escaping () -> Void) { Timer.scheduledTimer(withTimeInterval: t, repeats: false) { _ in f() } }
    // Injection 1: recorder stop with ok=false (delegate callback) at 10 s.
    var n1 = 0, tFail1 = Date()
    at(secs / 9) { n1 = opens(); tFail1 = Date(); FakeRecorder.created.last!.fail(silently: false) }
    at(secs / 9 + 1.2) {
        check(opens() == n1 + 1, "ok=false: new segment opened (segments \(n1) -> \(opens()))")
        if opens() > n1 { let d = rec.segmentOpenTimes[n1].timeIntervalSince(tFail1); check(d < 1.0, String(format: "ok=false: new segment %.2f s after failure", d)) }
    }
    // Injection 2: route change (device switch). Recorder is dead and no delegate fires.
    var n2 = 0, tFail2 = Date()
    at(secs * 4 / 9) { n2 = opens(); tFail2 = Date(); FakeRecorder.created.last!.fail(silently: true); rec.testRouteChange() }
    at(secs * 4 / 9 + 1.7) {
        check(opens() == n2 + 1, "route change: new segment opened (segments \(n2) -> \(opens()))")
        if opens() > n2 { let d = rec.segmentOpenTimes[n2].timeIntervalSince(tFail2); check(d < 1.0, String(format: "route change: new segment %.2f s after switch", d)) }
    }
    // Injection 3: silent death, found by the 1 s tick.
    var n3 = 0, tFail3 = Date()
    at(secs * 7 / 9) { n3 = opens(); tFail3 = Date(); FakeRecorder.created.last!.fail(silently: true) }
    at(secs * 7 / 9 + 1.7) {
        check(opens() == n3 + 1, "silent death: new segment opened (segments \(n3) -> \(opens()))")
        if opens() > n3 { let d = rec.segmentOpenTimes[n3].timeIntervalSince(tFail3); check(d < 1.05, String(format: "silent death: new segment %.2f s after failure", d)) }
    }
    at(secs) {
        let mainBlocked = Date()
        rec.stop()
        check(Date().timeIntervalSince(mainBlocked) < 0.5, String(format: "stop() returned in %.3f s (join off main thread)", Date().timeIntervalSince(mainBlocked)))
    }
    func finish() {
        guard let j = joinedURL else { return }
        let written = FakeRecorder.created.reduce(AVAudioFramePosition(0)) { $0 + $1.written }
        let f = try! AVAudioFile(forReading: j)
        check(f.length == written, "joined frames \(f.length) == all frames written \(written) (no audio lost)")
        print(String(format: "segments=%d joined=%.1f s wall=%.1f s file=%@", FakeRecorder.created.count, Double(f.length) / 16000, Date().timeIntervalSince(t0), j.path))
        print(failures.isEmpty ? "ALL PASS" : "FAILED \(failures.count)")
        exit(failures.isEmpty ? 0 : 1)
    }
    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in finish() }
    RunLoop.main.run()
}

// Test-only entry point, deliberately outside the CLI modes and microphone paths.
if ProcessInfo.processInfo.environment["AWAKE_SELFTEST"] == "overnight" {
    exit(Model.checkOvernight() ? 0 : 1)
}

// Awake --snapshot <file.png>: renders the open panel with live numbers to a PNG and exits. For checks and judges.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--snapshot" {
    Model.backlight = nil // Snapshots must never change the real keyboard backlight.
    let env = ProcessInfo.processInfo.environment
    if let fake = env["AWAKE_FAKE_AC"], ["0", "1"].contains(fake) { Model.onACProvider = { fake == "1" } }
    let m = Model(monitorPower: false), h = Hover(), ops = Ops(), tx = Transcriber(), rec = Recorder()
    if env["AWAKE_SNAPSHOT_STATE"] == "overnight" { m.startOvernight() }
    if env["AWAKE_SNAPSHOT_STATE"] == "hint" {
        Model.onACProvider = { false }; m.startOvernight()
    }
    if env["AWAKE_SNAPSHOT_STATE"] == "ended" {
        Model.onACProvider = { true }; m.startOvernight()
        Model.onACProvider = { false }; m.powerChanged()
    }
    let usage = Usage(monitor: false)
    usage.loadForSnapshot()
    let (g, e) = Ops.load()
    if let g { ops.setForSnapshot(g) } else { FileHandle.standardError.write(Data((e ?? "load failed").utf8)); exit(1) }
    h.expanded = true; h.notch = CGSize(width: 200, height: 32); h.hasNotch = true
    h.openH = panelHeight(h.notch.height, tx, rec)
    MainActor.assumeIsolated {
        let r = ImageRenderer(content: NotchView(m: m, h: h, ops: ops, usage: usage, tx: tx, rec: rec).environment(\.colorScheme, .dark).background(Color(white: 0.2)))
        r.scale = 2
        guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { exit(1) }
        try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    exit(0)
}

// Awake --card <id> [--edit | --kill [why]]: retains the card command path and prints its final output line.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--card" {
    let ops = Ops(), id = CommandLine.arguments[2], rest = Array(CommandLine.arguments.dropFirst(3))
    let (g, e) = Ops.load()
    guard let g else { FileHandle.standardError.write(Data((e ?? "load failed").utf8)); exit(1) }
    ops.setForSnapshot(g)
    if rest.first == "--kill" { ops.killWhy = rest.dropFirst().joined(separator: " "); ops.kill(id) } else { ops.card(id, rest) }  // same card operation as the URL confirmation dialog
    while ops.cardBusy.contains(id) { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    print(ops.cardMsg[id] ?? "no message"); exit(0)
}

// Awake --transcribe <file> [--speakers] [--lang no|en|auto]: runs the same Transcriber the panel button runs, prints the
// status lines it would show and the output paths, and exits. For checks.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--transcribe" {
    let tx = Transcriber(), a = Array(CommandLine.arguments.dropFirst(3))
    let lang = a.firstIndex(of: "--lang").flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } ?? "auto"
    var last = ""
    tx.run(CommandLine.arguments[2], speakersOverride: a.contains("--speakers"), langOverride: lang)   // does not touch his saved toggles
    while tx.running { RunLoop.main.run(until: Date().addingTimeInterval(0.2)); if let s = tx.statusLine, s != last { last = s; print(s) } }
    print(tx.statusLine ?? "no status"); tx.outputs.forEach { print($0) }
    exit(tx.error == nil && tx.outputs.count == 3 ? 0 : 1)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
