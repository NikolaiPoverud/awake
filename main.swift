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

// MARK: - Sleep state

final class Model: ObservableObject {
    @Published private(set) var isOn = false
    @Published private(set) var minutes: Int?          // nil = indefinitely
    @Published private(set) var endsAt: Date?
    @Published private(set) var battery: Int?          // percent, only while on battery
    @Published var keepDisplay = UserDefaults.standard.object(forKey: "keepDisplay") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepDisplay, forKey: "keepDisplay"); if isOn { release(); acquire() } }
    }
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var withClaude = UserDefaults.standard.object(forKey: "withClaude") as? Bool ?? true {
        didSet { UserDefaults.standard.set(withClaude, forKey: "withClaude"); tick() }
    }
    @Published private(set) var claudeHolds = false   // the Claude assertion is active
    private var claudeAssertion: IOPMAssertionID = 0

    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?

    init() {
        battery = Self.batteryPercentOnBattery()
        // Always tick, so the battery reading stays fresh even while off.
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    var batteryLow: Bool { (battery ?? 100) <= 20 }

    func start(minutes: Int?) {
        battery = Self.batteryPercentOnBattery()
        if batteryLow { NSSound.beep(); return }
        release()
        acquire()
        guard assertion != 0 else { return }
        self.minutes = minutes
        endsAt = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        isOn = true
    }

    func stop() {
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
        if !isOn {
            if batteryLow { return "Off. Battery at 20% or less" }
            return claudeHolds ? "Claude is working. Screen can lock" : "Mac sleeps normally"
        }
        guard let end = endsAt else { return "Awake until you turn it off" }
        let mins = max(1, Int(ceil(end.timeIntervalSinceNow / 60)))
        return mins >= 60 ? "\(mins / 60) h \(mins % 60) min left" : "\(mins) min left"
    }
}

// MARK: - Ops glance (ops-glance.py reads the board, the dispatcher and launchd; zero-base 25 Nov 2026)

struct Glance: Decodable {
    struct Item: Decodable { let id: String; let kind: String; let text: String; let age_h: Double?; let open: String? }
    struct Dispatch: Decodable {
        let paused: Bool; let loaded: Bool; let ok: Bool; let last_tick: String?; let age_min: Int?
        let live: Int; let max_live: Int?; let starts_today: Int; let max_day: Int?
        let usd_today: Double; let usd_cap: Double?; let pause_file: String; let log: String?; let runs: String?
    }
    struct Job: Decodable { let label: String; let status: String; let log: String? }
    struct Launchd: Decodable { let jobs: Int; let failed: [Job] }
    struct Card: Decodable { let id: String; let type: String; let state: String; let summary: String; let does: String
                             let age_h: Double?; let error: String?; let open: String?
                             let source: String?; let source_open: [String]? }   // dream cards: where the idea came from
    let waiting: [Item]; let names_you: [String]; let digest: String?; let board: String
    let morning: String?; let morning_new: Bool?   // Morning 1-1 brief (25 Nov 2026): today's page, and true until he opens it
    let dispatch: Dispatch; let launchd: Launchd; let closed_today: [String]
    let cards: [Card]; let max_cards: Int?; let card_approve: String
}

// The script ships inside the app (build.sh copies it to Resources).
let glanceScript = Bundle.main.path(forResource: "ops-glance", ofType: "py")
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("src/Awake/ops-glance.py").path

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

    // Decision cards (queue design 25 Nov 2026). A button runs bin/card-approve; his click is the approval (the script logs it).
    @Published var cardBusy: Set<String> = []
    @Published var armed: String? = nil
    func arm(_ key: String) -> Bool {
        if armed == key { armed = nil; return true }
        armed = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.armed == key { self?.armed = nil } }
        return false
    }
    @Published var cardMsg: [String: String] = [:]
    // Kill asks why inline (25 Nov 2026): the first click opens a text field in the panel, Confirm passes the text to --kill.
    @Published var killing: String? = nil { didSet { DispatchQueue.main.async { self.onChange?() } } }   // the why-row needs panel height
    @Published var killWhy = ""
    static func killReason(_ why: String) -> String {
        let t = why.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? "no reason given" : t }
    func kill(_ id: String) { let why = Ops.killReason(killWhy); killing = nil; killWhy = ""; card(id, ["--kill", why]) }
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

    func togglePause() {
        guard let d = g?.dispatch else { return }
        let fm = FileManager.default
        if d.paused { try? fm.removeItem(atPath: d.pause_file) }
        else { fm.createFile(atPath: d.pause_file, contents: Data("Paused from Awake \(ISO8601DateFormatter().string(from: Date()))\n".utf8)) }
        refresh()
    }

    // orange: something waits on him, or a launchd job failed. red: the dispatcher is down or stale, or the read failed.
    enum Alert { case none, orange, red }
    var alert: Alert {
        guard let g else { return error == nil ? .none : .red }
        if !g.dispatch.paused && !g.dispatch.ok { return .red }
        if !g.cards.isEmpty || !g.waiting.isEmpty || !g.launchd.failed.isEmpty { return .orange }
        return .none
    }

    var rows: Int { min(g?.waiting.count ?? 0, maxRows) }
}

let maxRows = 6
let maxCardRows = 10   // = MAX_CARDS: every open card gets its buttons (25 Nov: "nothing that waits on him may lack a button")

// Opens a file as text. A script is never run by a click.
func openText(_ path: String?) {
    guard let path, FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-t", path]
    try? p.run()
}

// Opens the Morning 1-1 page in the browser and marks today's brief as seen (<day>.seen next to it). No page: beep.
func openMorning(_ path: String?) {
    guard let path, FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
    let u = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    FileManager.default.createFile(atPath: u.deletingPathExtension().path + ".seen", contents: Data())
    NSWorkspace.shared.open(u)
}

func ageText(_ h: Double?) -> String {
    guard let h else { return "" }
    return h < 1 ? "\(max(1, Int(h * 60))) m" : h < 48 ? "\(Int(h)) h" : "\(Int(h / 24)) d"
}

// MARK: - Transcribe (26 Nov 2026): runs ~/.claude/bin/transcribe on a file he drops or picks.
// Files only. Awake never opens the microphone ("never listen to my mic again", 23 Nov). Everything runs on the Mac.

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
// Stops on Stop, on sleep, on screen lock, on quit, and after 3 h. The file stays in ~/Documents/Meetings.

final class Recorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    static let cap: TimeInterval = 3 * 3600
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Meetings")
    @Published private(set) var on = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var note: String?
    private var rec: AVAudioRecorder?
    private var tick: Timer?
    private var hold: IOPMAssertionID = 0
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
        try? FileManager.default.createDirectory(at: Recorder.dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = Recorder.dir.appendingPathComponent(f.string(from: Date()) + ".m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000]
        guard let r = try? AVAudioRecorder(url: url, settings: settings) else { note = "Could not open the recorder"; onChange?(); return }
        r.delegate = self
        guard r.record(forDuration: Recorder.cap) else { note = "Recording did not start"; onChange?(); return }
        rec = r; on = true; elapsed = 0; note = nil
        // An idle display sleep or auto-lock would stop a long meeting, so the screen stays on while recording.
        // A lock or sleep he triggers himself still stops it.
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Awake: recording a meeting" as CFString, &hold) != kIOReturnSuccess { hold = 0 }
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let r = self.rec else { return }
            self.elapsed = r.currentTime; self.onChange?()
        }
        onChange?()
    }

    func stop(_ why: String = "stop") {
        guard on, let r = rec else { return }
        note = why == "stop" ? nil : "Stopped: \(why)"
        r.stop()   // the delegate finishes the file and hands it on
    }

    func audioRecorderDidFinishRecording(_ r: AVAudioRecorder, successfully ok: Bool) {
        DispatchQueue.main.async {
            if self.note == nil && self.elapsed >= Recorder.cap - 5 { self.note = "Stopped: 3 h cap" }
            if self.hold != 0 { IOPMAssertionRelease(self.hold); self.hold = 0 }
            self.tick?.invalidate(); self.tick = nil; self.rec = nil; self.on = false
            self.onChange?()
            if ok { self.onFinished?(r.url) } else { self.note = "Recording failed" }
        }
    }

    var clock: String { let s = Int(elapsed); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60) }
}

// MARK: - Notch panel

final class Hover: ObservableObject {
    @Published var openH: CGFloat = 176
    @Published var expanded = false
    @Published var notch = CGSize(width: 200, height: 32)
    @Published var hasNotch = false
}

let openW: CGFloat = 400
let baseH: CGFloat = 176      // the sleep controls
func txHeight(_ tx: Transcriber, _ rec: Recorder) -> CGFloat { 26 + 14 + (tx.statusLine == nil && rec.note == nil ? 0 : rowH) }   // the transcribe row(s) + spacing
let rowH: CGFloat = 20
func opsHeight(_ ops: Ops) -> CGFloat {
    guard let g = ops.g else { return 30 }
    let more: CGFloat = g.waiting.count > maxRows || !g.names_you.isEmpty ? rowH : 0
    let nc = min(g.cards.count, maxCardRows)
    let ns = g.cards.prefix(maxCardRows).filter { $0.source != nil }.count
    let cardsH: CGFloat = 24 + CGFloat(nc) * (2 * rowH + 6) + CGFloat(ns) * rowH + (ops.killing != nil ? rowH : 0) + (g.cards.count > maxCardRows ? rowH : 0) + 8
    return cardsH + 24 + CGFloat(ops.rows) * rowH + more + 14 + 4 * rowH + 8
}

struct NotchView: View {
    @ObservedObject var m: Model
    @ObservedObject var h: Hover
    @ObservedObject var ops: Ops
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

    // Transcribe a file he drops on the panel or picks. Files only, never the microphone.
    var txView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: tx.pick) {
                    Label(tx.dropping ? "Drop file" : "Transcribe...", systemImage: "waveform")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(tx.dropping ? Color.black : .white)
                        .padding(.horizontal, 9).frame(height: 22)
                        .background(Capsule().fill(tx.dropping ? Color.orange : Color.white.opacity(0.12)))
                }.buttonStyle(.plain).disabled(tx.running).help("Pick an audio or video file, or drop one on this panel. Runs on this Mac. Never uses the microphone.")
                Button { rec.on ? rec.stop() : rec.startFromRecordButton() } label: {
                    Label(rec.on ? "Stop \(rec.clock)" : "Record", systemImage: rec.on ? "stop.fill" : "record.circle")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(rec.on ? Color.white : .red)
                        .padding(.horizontal, 9).frame(height: 22)
                        .background(Capsule().fill(rec.on ? Color.red : Color.white.opacity(0.12)))
                }.buttonStyle(.plain).disabled(tx.running && !rec.on)
                    .help(rec.on ? "Stops and transcribes with speakers" : "Records this meeting from the microphone until you press Stop (3 h cap, stops on sleep or lock). Saved in ~/Documents/Meetings. Nothing leaves the Mac.")
                pill("Speakers", tx.speakers) { tx.speakers.toggle() }
                Button { tx.lang = ["auto": "no", "no": "en", "en": "auto"][tx.lang] ?? "auto" } label: {
                    Text("Lang: \(tx.lang)").font(.system(size: 11)).foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("auto, no or en. Click to change.")
                Spacer()
                if tx.running { ProgressView(value: Double(tx.pct), total: 100).frame(width: 60) }
                if !tx.outputs.isEmpty && !tx.running {
                    cardButton("Copy", "doc.on.doc", .white, false, help: "Copies the transcript text") { tx.copyText() }
                    cardButton("Finder", "folder", .white, false, help: "Shows the .txt, .srt and .json in Finder") { tx.reveal() }
                }
            }.frame(height: 26)
            if let s = rec.note ?? tx.statusLine {
                Text(s).font(.system(size: 10)).foregroundStyle(tx.error != nil ? Color.red : .secondary).lineLimit(1).truncationMode(.middle)
                    .frame(height: rowH).help(tx.file ?? "")
            }
        }
    }

    // Approve and Kill need a second click within 4 s, so a pass of the pointer never sends.
    var armed: String? { ops.armed }
    func arm(_ key: String) -> Bool { ops.arm(key) }

    func cardButton(_ title: String, _ icon: String, _ tint: Color, _ armedNow: Bool, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(armedNow ? "Sure?" : title, systemImage: icon).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(armedNow ? Color.black : tint).padding(.horizontal, 7).frame(height: 18)
                .background(Capsule().fill(armedNow ? tint : Color.white.opacity(0.12)))
        }.buttonStyle(.plain).help(help)
    }

    func cardsView(_ g: Glance) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let n = g.cards.count, cap = g.max_cards ?? 10
            HStack(spacing: 6) {
                Text(n == 0 ? "No cards to decide" : "\(n) card\(n == 1 ? "" : "s") to decide")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(n == 0 ? Color.green : n >= cap ? .red : .orange)
                Spacer()
                Text("cap \(cap)" + (n >= cap ? " · dispatch holds" : "")).font(.system(size: 11)).foregroundStyle(n >= cap ? .red : .secondary)
            }.frame(height: 24)
            ForEach(g.cards.prefix(maxCardRows), id: \.id) { c in
                let busy = ops.cardBusy.contains(c.id)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(c.type).font(.system(size: 9, weight: .semibold)).foregroundStyle(.black)
                            .padding(.horizontal, 5).frame(width: 74, height: 14).background(Capsule().fill(c.state == "failed" ? Color.red : Color.green))
                        Text(c.id).font(.system(size: 11, weight: .medium).monospacedDigit()).frame(width: 40, alignment: .leading)
                        Text(c.summary).font(.system(size: 11)).lineLimit(1).help(c.summary)
                        Spacer(minLength: 4)
                        Text(ageText(c.age_h)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    }.frame(height: rowH)
                    HStack(spacing: 6) {
                        let note = ops.cardMsg[c.id] ?? c.error ?? (c.state == "queued" ? "approved, sends at 06:30" : "runs: " + c.does)
                        Text(note).font(.system(size: 10)).foregroundStyle(c.error != nil && ops.cardMsg[c.id] == nil ? Color.red : .secondary)
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4).help(note)
                        if busy { ProgressView().controlSize(.mini) }
                        cardButton("Approve", "checkmark", .green, armed == "a" + c.id, help: "Runs: \(c.does). Click twice. Re-judges first if the text changed.") {
                            if arm("a" + c.id) { ops.card(c.id, []) } }.disabled(busy || c.state == "queued")
                        cardButton("Edit", "pencil", .white, false, help: "Opens the text. Approve after an edit re-judges it.") { ops.card(c.id, ["--edit"]) }.disabled(busy)
                        cardButton("Kill", "xmark", .red, false, help: "Asks why, then closes the card and drops the item.") {
                            if ops.killing == c.id { ops.killing = nil } else { ops.killing = c.id; ops.killWhy = "" } }.disabled(busy)
                    }.frame(height: rowH)
                    if ops.killing == c.id {   // inline, not a pop-up: why? -> Confirm kill. Empty still kills ("no reason given").
                        HStack(spacing: 6) {
                            TextField("why? optional", text: $ops.killWhy).textFieldStyle(.roundedBorder).font(.system(size: 10))
                                .onSubmit { ops.kill(c.id) }
                            cardButton("Confirm kill", "xmark", .red, false, help: "Kills the card with this reason. The dream does not repropose it.") { ops.kill(c.id) }
                            cardButton("Cancel", "arrow.uturn.left", .white, false, help: "Keeps the card.") { ops.killing = nil }
                        }.frame(height: rowH).padding(.leading, 4)
                    }
                    if let src = c.source {   // one source line; a click opens the vault note(s)
                        Button { for p in c.source_open ?? [] { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } } label: {
                            Text(src).font(.system(size: 10)).underline().foregroundStyle(Color.blue).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
                        }.buttonStyle(.plain).help("Opens: " + (c.source_open ?? []).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")).frame(height: rowH)
                    }
                }.padding(.bottom, 6)
            }
            if n > maxCardRows {
                Text("+\(n - maxCardRows) more: card-approve --list").font(.system(size: 10)).foregroundStyle(.secondary).frame(height: rowH)
            }
            Divider().overlay(Color.white.opacity(0.15)).padding(.top, 2).padding(.bottom, 6)
        }
    }

    // Three questions: what needs me now, is the machine healthy, what closed today.
    var opsView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let g = ops.g {
                cardsView(g)
                let n = g.waiting.count
                Button { openMorning(g.morning); ops.refresh() } label: {
                    HStack(spacing: 6) {
                        Text(n == 0 ? "Nothing waits on you" : "\(n) wait\(n == 1 ? "s" : "") on you" + (g.waiting.first?.age_h).map { " · oldest \(ageText($0))" }.orEmpty)
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(n == 0 ? Color.green : .orange)
                        Spacer()
                        Text("Morning 1-1 ›").font(.system(size: 11, weight: g.morning_new == true ? .bold : .regular))
                            .foregroundStyle(g.morning_new == true ? Color.orange : .secondary)
                    }.frame(height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Opens today's Morning 1-1 brief (07:30). Type /morning-1-1 in Claude to walk it.")
                ForEach(g.waiting.prefix(maxRows), id: \.id) { it in
                    Button { openText(it.open) } label: {
                        HStack(spacing: 6) {
                            Text(it.kind).font(.system(size: 9, weight: .semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 5).frame(width: 62, height: 14)
                                .background(Capsule().fill(it.kind == "yes?" ? Color.green : .orange))
                            Text(it.id).font(.system(size: 11, weight: .medium).monospacedDigit()).frame(width: 36, alignment: .leading)
                            Text(it.text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(ageText(it.age_h)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                            Image(systemName: it.open == nil ? "minus" : "arrow.up.forward.square").font(.system(size: 10)).foregroundStyle(.secondary)
                        }.frame(height: rowH).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(it.text + (it.open.map { "\nOpens " + $0 } ?? "\nNo file to open"))
                }
                if n > maxRows || !g.names_you.isEmpty {
                    let more = max(0, n - maxRows)
                    Button { openText(g.digest) } label: {
                        Text((more > 0 ? "+\(more) more. " : "") + (g.names_you.isEmpty ? "" : "\(g.names_you.count) other board items name you as next step"))
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: rowH, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(g.names_you.joined(separator: ", "))
                }
                Divider().overlay(Color.white.opacity(0.15)).padding(.vertical, 6)
                machine(g)
            } else {
                Text(ops.error ?? "Reading ops status...")
                    .font(.system(size: 12)).foregroundStyle(ops.error == nil ? Color.secondary : .red).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func machine(_ g: Glance) -> some View {
        let d = g.dispatch
        let state = d.paused ? "paused" : !d.loaded ? "not loaded" : d.ok ? "on" : "stale"
        let color: Color = d.paused ? .yellow : d.ok ? .green : .red
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { openText(d.log) } label: {
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        Text("Dispatch \(state)").font(.system(size: 11, weight: .medium))
                        Text("· last \(d.last_tick ?? "never") · \(d.live)/\(d.max_live.map(String.init) ?? "?") live")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("Opens dispatch.log")
                Spacer()
                Button(action: ops.togglePause) {
                    Label(d.paused ? "Resume" : "Pause", systemImage: d.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 10, weight: .medium)).padding(.horizontal, 8).frame(height: 18)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }.buttonStyle(.plain).help(d.paused ? "Removes PAUSE-DISPATCH" : "Creates PAUSE-DISPATCH (the kill switch)")
            }.frame(height: rowH)
            line(d.usd_cap.map { d.usd_today > $0 * 0.8 } ?? false ? .orange : .green,
                 String(format: "Today $%.2f", d.usd_today) + (d.usd_cap.map { String(format: " of $%.0f cap", $0) } ?? "")
                 + " · \(d.starts_today)/\(d.max_day.map(String.init) ?? "?") starts", d.runs)
            let f = g.launchd.failed
            line(f.isEmpty ? .green : .red, f.isEmpty ? "launchd: \(g.launchd.jobs) jobs OK"
                 : "launchd: \(f.count) failed: " + f.map { "\($0.label) (\($0.status))" }.joined(separator: ", "), f.first?.log)
            line(g.closed_today.isEmpty ? .gray : .green, "Judge PASS today: \(g.closed_today.count)"
                 + (g.closed_today.isEmpty ? "" : " · " + g.closed_today.joined(separator: ", ")), g.board)
        }
    }

    func line(_ c: Color, _ text: String, _ path: String?) -> some View {
        Button { if path != nil { openText(path) } } label: {
            HStack(spacing: 6) {
                Circle().fill(c).frame(width: 7, height: 7)
                Text(text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }.frame(height: rowH).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(path == nil).help(path.map { "Opens " + $0 } ?? "")
    }

    var content: some View {
        VStack(spacing: 14) {
            opsView
            Divider().overlay(Color.white.opacity(0.15))
            txView
            HStack(spacing: 14) {
                Button(action: m.toggle) {
                    Image(systemName: m.isOn ? "cup.and.saucer.fill" : "cup.and.saucer")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(m.isOn ? .black : .white)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(m.isOn ? Color.orange : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help(m.isOn ? "Turn off" : "Keep awake")
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.isOn ? "Awake" : m.claudeHolds ? "Awake with Claude" : "Off").font(.system(size: 15, weight: .semibold))
                    Text(m.statusText).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                if let b = m.battery {
                    Label("\(b)%", systemImage: b <= 20 ? "battery.25" : "battery.75")
                        .font(.system(size: 11)).foregroundStyle(b <= 20 ? .red : .secondary)
                }
            }
            HStack(spacing: 6) {
                ForEach([(nil, "∞"), (15, "15m"), (30, "30m"), (60, "1h"), (120, "2h"), (240, "4h")], id: \.1) { mins, label in
                    let selected = m.isOn && m.minutes == mins
                    Button { m.start(minutes: mins) } label: {
                        Text(label).font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background(Capsule().fill(selected ? Color.orange : Color.white.opacity(0.1)))
                            .foregroundStyle(selected ? .black : .white)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 14) {
                pill("With Claude", m.withClaude) { m.withClaude.toggle() }
                pill("Display on", m.keepDisplay) { m.keepDisplay.toggle() }
                pill("At login", m.openAtLogin) { m.toggleLogin() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    func pill(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11)).foregroundStyle(on ? .white : .secondary)
        }
        .buttonStyle(.plain)
    }
}

extension Optional where Wrapped == String { var orEmpty: String { self ?? "" } }

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class App: NSObject, NSApplicationDelegate {
    let model = Model()
    let hover = Hover()
    let ops = Ops()
    let tx = Transcriber()
    let rec = Recorder()
    var opsTimer: Timer?
    var panel: Panel!
    var screen: NSScreen?
    var placedFor = NSRect.zero        // the screen frame the panel was last placed for
    var closeWork: DispatchWorkItem?
    var dwellStart: Date?
    var pinUntil = Date.distantPast    // a menu-bar click keeps the panel open 8 s, so the pointer can travel to it

    // Menu-bar badge (25 Nov 2026, "how do I get noticed"): an orange count while decision cards are open, hidden at 0.
    // No pop-up and no sound (his 17 Nov rule). A click opens the notch panel.
    lazy var statusItem: NSStatusItem = {
        let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        s.button?.target = self; s.button?.action = #selector(badgeClick)
        s.button?.toolTip = "Decision cards wait in Awake. Click to open."
        return s
    }()
    @objc func badgeClick() { pinUntil = Date().addingTimeInterval(8); setExpanded(true, why: "menubar-badge") }
    func updateBadge() {
        if rec.on {   // recording wins the badge: red dot + timer, always visible
            statusItem.isVisible = true
            statusItem.button?.attributedTitle = NSAttributedString(string: " ● REC \(rec.clock) ", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.systemRed])
            statusItem.button?.toolTip = "Awake is recording. Click to open the panel and press Stop."
            return
        }
        statusItem.button?.toolTip = "Decision cards wait in Awake. Click to open."
        let n = ops.g?.cards.count ?? 0, oneOnOne = ops.g?.morning_new == true   // "1-1" shows until today's brief is opened
        statusItem.isVisible = n > 0 || oneOnOne
        guard n > 0 || oneOnOne else { return }
        let failed = ops.g?.cards.contains { $0.state == "failed" } ?? false
        statusItem.button?.attributedTitle = NSAttributedString(string: oneOnOne ? (n > 0 ? " 1-1 · \(n) " : " 1-1 ") : " \(n) ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.black,
            .backgroundColor: failed ? NSColor.systemRed : NSColor.systemOrange])
        // Proof for checks (no screen recording here): the badge's own window frame, written once per change of count.
        let f = statusItem.button?.window?.frame ?? .zero, line = "badge \(n) visible=\(statusItem.isVisible) frame=\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))\n"
        if line != lastBadge { lastBadge = line
            try? Data(line.utf8).write(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Awake-badge.log")) }
    }
    var lastBadge = ""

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

    func applicationDidFinishLaunching(_: Notification) {
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: NotchView(m: model, h: hover, ops: ops, tx: tx, rec: rec))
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
        let f = s.frame
        panel.setFrame(NSRect(x: f.midX - (openW + 20) / 2, y: f.maxY - (hover.openH + 20),
                              width: openW + 20, height: hover.openH + 20), display: true)
    }

    // The panel grows with the agent list. The window is resized with it so it never blocks clicks below.
    func resize() {
        hover.openH = baseH + opsHeight(ops) + txHeight(tx, rec) + 48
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

// Awake --snapshot <file.png>: renders the open panel with live numbers to a PNG and exits. For checks and judges.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--snapshot" {
    let m = Model(), h = Hover(), ops = Ops(), tx = Transcriber(), rec = Recorder()
    let (g, e) = Ops.load()
    if let g { ops.setForSnapshot(g) } else { FileHandle.standardError.write(Data((e ?? "load failed").utf8)); exit(1) }
    if let k = ProcessInfo.processInfo.environment["AWAKE_KILLING"] { ops.killing = k; ops.killWhy = ProcessInfo.processInfo.environment["AWAKE_KILL_WHY"] ?? "" }  // check: render the open why-field
    h.expanded = true; h.notch = CGSize(width: 200, height: 32); h.hasNotch = true
    h.openH = baseH + opsHeight(ops) + txHeight(tx, rec) + 48
    MainActor.assumeIsolated {
        let r = ImageRenderer(content: NotchView(m: m, h: h, ops: ops, tx: tx, rec: rec).environment(\.colorScheme, .dark).background(Color(white: 0.2)))
        r.scale = 2
        guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { exit(1) }
        try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    exit(0)
}

// Awake --card <id> [--edit | --kill [why]]: runs the same Ops.card call the card buttons run (Process, env, last output line), prints
// the line the panel would show, and exits. For checks: the buttons themselves only add the second-click guard in front of this.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--card" {
    let ops = Ops(), id = CommandLine.arguments[2], rest = Array(CommandLine.arguments.dropFirst(3))
    let (g, e) = Ops.load()
    guard let g else { FileHandle.standardError.write(Data((e ?? "load failed").utf8)); exit(1) }
    ops.setForSnapshot(g)
    if rest.first == "--kill" { ops.killWhy = rest.dropFirst().joined(separator: " "); ops.kill(id) } else { ops.card(id, rest) }  // same path as Confirm kill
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
