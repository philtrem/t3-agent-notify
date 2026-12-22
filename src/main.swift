import AppKit
import CoreGraphics
import Darwin
import Foundation

// MARK: - Constants & Types

let kT3BundleId = "com.t3tools.t3code"
let kT3AppName = "T3 Code"
let kLockFilePath = "/tmp/agent-notify.lock"
let kPidFilePath = "/tmp/agent-notify.pid"
let kQueueFilePath = "/tmp/t3-notify-queue.json"
let kWatchFilePath = "/tmp/t3-notify-watch.json"
let kMonitorPidFilePath = "/tmp/t3-notify-monitor.pid"
let kMonitorLockFilePath = "/tmp/t3-notify-monitor.lock"
let kDefaultT3CLIPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".t3/bin/t3").path
let kDefaultNotifyBinPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".local/bin/agent-notify").path
let kDefaultSoundName = "Pop"
let kSoundDisableValues: Set<String> = ["none", "off", "false", "0", "silent", "mute"]
let kDefaultIdleMinutes = 5
let kMinIdleMinutes = 1
let kMaxIdleMinutes = 1440
let kIdleDisableValues: Set<String> = ["none", "off", "false", "0", "disabled", "no"]
let kIdleEnableValues: Set<String> = ["on", "true", "1", "enabled", "yes"]
let kSinglePanelWidth: CGFloat = 516
let kMultiPanelWidth: CGFloat = 532
let kStaleItemTTL: TimeInterval = 24 * 60 * 60
let kMaxWatchTTL: TimeInterval = 2 * 60 * 60
let kActiveRunStatuses: Set<String> = ["running", "preparing", "queued", "starting"]
let kSuppressedStatuses: Set<String> = ["interrupted", "cancelled", "rolled_back"]

enum AlertKind: String, Codable, Sendable {
    case approval
    case secret
    case input
    case ready

    var priority: Int {
        switch self {
        case .approval: return 0
        case .secret: return 1
        case .input: return 2
        case .ready: return 3
        }
    }

    var heading: String {
        switch self {
        case .approval: return "Approval Needed"
        case .secret: return "Credential Requested"
        case .input: return "Input Needed"
        case .ready: return "Response Ready"
        }
    }

    var shortStatus: String {
        switch self {
        case .approval: return "Needs approval"
        case .secret: return "Credential requested"
        case .input: return "Needs input"
        case .ready: return "Response ready"
        }
    }

    var detailVerb: String {
        switch self {
        case .approval: return "Waiting for your approval"
        case .secret: return "Waiting for a credential"
        case .input: return "Waiting for your input"
        case .ready: return "Finished its turn"
        }
    }
}

struct WatchedThread: Codable, Equatable, Sendable {
    var id: String
    var project: String?
    var snippet: String?
    var transcriptPath: String? = nil
    var startedAt: TimeInterval
    var lastNotifiedKey: String
}

struct QueueItem: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var project: String?
    var snippet: String?
    var kind: AlertKind
    var updatedAt: TimeInterval
    var titleResolved: Bool
    var lastMessage: String? = nil
    var waitingFor: String? = nil
    var provider: String? = nil
    var snoozeUntil: TimeInterval? = nil
    var isReminded: Bool? = nil
    var idlePendingSince: TimeInterval? = nil

    var isSnoozed: Bool { snoozeUntil != nil }
    var isIdlePending: Bool { snoozeUntil == nil && idlePendingSince != nil }
}

struct Preferences: Codable {
    var remindMinutes: Int = 5
    var soundEnabled: Bool = true
    var soundName: String = kDefaultSoundName
    var notifyWhenIdle: Bool = true
    var idleMinutes: Int = kDefaultIdleMinutes

    static let allowedMinutes: [Int] = [2, 5, 15, 30]
    static let idleMinutePresets: [Int] = [1, 2, 3, 5, 10, 15, 30]
    static let minIdleMinutes: Int = kMinIdleMinutes
    static let maxIdleMinutes: Int = kMaxIdleMinutes
    static let preferredSoundOrder: [String] = [
        "Pop", "Glass", "Tink", "Ping", "Hero", "Submarine",
        "Purr", "Bottle", "Blow", "Frog", "Funk", "Morse",
    ]

    static func clampedIdleMinutes(_ minutes: Int) -> Int {
        min(maxIdleMinutes, max(minIdleMinutes, minutes))
    }

    static func availableSystemSounds() -> [String] {
        let fm = FileManager.default
        let systemSoundsDir = "/System/Library/Sounds"
        let allowedExts: Set<String> = ["aiff", "aif", "wav", "caf", "m4a", "mp3"]
        var found = Set<String>()
        if let entries = try? fm.contentsOfDirectory(atPath: systemSoundsDir) {
            for entry in entries {
                let ext = (entry as NSString).pathExtension.lowercased()
                guard allowedExts.contains(ext) else { continue }
                let base = (entry as NSString).deletingPathExtension
                if !base.isEmpty { found.insert(base) }
            }
        }
        guard !found.isEmpty else { return preferredSoundOrder }
        let ordered = preferredSoundOrder.filter { found.contains($0) }
        return ordered.isEmpty ? preferredSoundOrder : ordered
    }

    enum CodingKeys: String, CodingKey {
        case remindMinutes
        case soundEnabled
        case soundName
        case notifyWhenIdle
        case idleMinutes
    }

    init(
        remindMinutes: Int = 5,
        soundEnabled: Bool = true,
        soundName: String = kDefaultSoundName,
        notifyWhenIdle: Bool = true,
        idleMinutes: Int = kDefaultIdleMinutes
    ) {
        self.remindMinutes = Self.allowedMinutes.contains(remindMinutes) ? remindMinutes : 5
        self.soundEnabled = soundEnabled
        let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.soundName = trimmed.isEmpty ? kDefaultSoundName : trimmed
        self.notifyWhenIdle = notifyWhenIdle
        self.idleMinutes = Self.clampedIdleMinutes(idleMinutes)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mins = try c.decodeIfPresent(Int.self, forKey: .remindMinutes) ?? 5
        self.remindMinutes = Self.allowedMinutes.contains(mins) ? mins : 5
        self.soundEnabled = try c.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
        let rawSound = try c.decodeIfPresent(String.self, forKey: .soundName)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.soundName = rawSound.isEmpty ? kDefaultSoundName : rawSound
        self.notifyWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .notifyWhenIdle) ?? true
        let rawIdle = try c.decodeIfPresent(Int.self, forKey: .idleMinutes) ?? kDefaultIdleMinutes
        self.idleMinutes = Self.clampedIdleMinutes(rawIdle)
    }

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("agent-notify", isDirectory: true)
            .appendingPathComponent("prefs.json", isDirectory: false)
    }

    static func modificationDate() -> Date? {
        try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date
    }

    static func load() -> Preferences {
        guard let data = try? Data(contentsOf: fileURL),
              let prefs = try? JSONDecoder().decode(Preferences.self, from: data) else {
            return Preferences()
        }
        return prefs
    }

    func save() {
        let url = Preferences.fileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

struct CLIOptions {
    var detach: Bool = false
    var verifyBeforeEnqueue: Bool = false
    var forceShow: Bool = false
    var resetQueue: Bool = false
    var clearThreadId: String? = nil
    var clearAll: Bool = false
    var watchThreadId: String? = nil
    var unwatchThreadId: String? = nil
    var runMonitor: Bool = false
    var showSettings: Bool = false
    var showHelp: Bool = false
    var setIdleNotify: Bool? = nil
    var setIdleMinutes: Int? = nil
    var settingsParseError: String? = nil

    var threadId: String = ""
    var title: String? = nil
    var project: String? = nil
    var snippet: String? = nil
    var waitingFor: String? = nil
    var transcriptPath: String? = nil
    var provider: String? = nil
    var kind: AlertKind = .ready
    var soundName: String? = nil
    var disableSound: Bool = false
    var idleMinutesOverride: Int? = nil
    var disableIdleNotify: Bool = false
    var t3CLIPath: String = ProcessInfo.processInfo.environment["T3CODE_CLI_PATH"] ?? kDefaultT3CLIPath
    var snoozeScaleSeconds: Int = 60
    var idleScaleSeconds: Int = 60

    func effectiveIdleNotifyEnabled(prefs: Preferences) -> Bool {
        if disableIdleNotify { return false }
        if idleMinutesOverride != nil { return true }
        return prefs.notifyWhenIdle
    }

    func effectiveIdleMinutes(prefs: Preferences) -> Int {
        idleMinutesOverride ?? prefs.idleMinutes
    }

    func effectiveIdleThresholdSeconds(prefs: Preferences) -> TimeInterval {
        TimeInterval(effectiveIdleMinutes(prefs: prefs) * idleScaleSeconds)
    }

    func appendForwardedFlags(to args: inout [String]) {
        if forceShow { args.append("--force") }
        if disableSound {
            args.append("--no-sound")
        } else if let sound = soundName, !sound.isEmpty {
            args.append(contentsOf: ["--sound", sound])
        }
        if snoozeScaleSeconds != 60 {
            args.append(contentsOf: ["--snooze-unit-seconds", "\(snoozeScaleSeconds)"])
        }
        if disableIdleNotify {
            args.append("--no-idle-notify")
        } else if let idleMins = idleMinutesOverride {
            args.append(contentsOf: ["--idle-minutes", "\(idleMins)"])
        }
        if idleScaleSeconds != 60 {
            args.append(contentsOf: ["--idle-unit-seconds", "\(idleScaleSeconds)"])
        }
    }

    static func parse(_ args: [String]) -> CLIOptions {
        var opt = CLIOptions()
        var i = 1
        while i < args.count {
            let flag = args[i]
            let nextValue: () -> String? = {
                if i + 1 < args.count {
                    i += 1
                    return args[i]
                }
                return nil
            }
            switch flag {
            case "--help", "-h":
                opt.showHelp = true
            case "--show-settings":
                opt.showSettings = true
            case "--set-idle-notify":
                if let v = nextValue() {
                    let lower = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if kIdleEnableValues.contains(lower) {
                        opt.setIdleNotify = true
                    } else if kIdleDisableValues.contains(lower) {
                        opt.setIdleNotify = false
                    } else {
                        opt.settingsParseError = "Invalid value for --set-idle-notify: '\(v)' (expected on or off)"
                    }
                } else {
                    opt.settingsParseError = "Missing value for --set-idle-notify (expected on or off)"
                }
            case "--set-idle-minutes":
                if let v = nextValue() {
                    let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = trimmed.lowercased()
                    if kIdleDisableValues.contains(lower) {
                        opt.setIdleNotify = false
                    } else if let n = Int(trimmed), n >= 1 {
                        opt.setIdleMinutes = Preferences.clampedIdleMinutes(n)
                        opt.setIdleNotify = true
                    } else {
                        opt.settingsParseError = "Invalid value for --set-idle-minutes: '\(v)' (expected a positive integer 1–\(Preferences.maxIdleMinutes) or off)"
                    }
                } else {
                    opt.settingsParseError = "Missing value for --set-idle-minutes (expected a positive integer 1–\(Preferences.maxIdleMinutes) or off)"
                }
            case "--detach":
                opt.detach = true
            case "--verify-and-enqueue":
                opt.verifyBeforeEnqueue = true
            case "--force":
                opt.forceShow = true
            case "--reset":
                opt.resetQueue = true
            case "--clear-all":
                opt.clearAll = true
            case "--monitor":
                opt.runMonitor = true
            case "--watch-thread":
                if let v = nextValue(), !v.isEmpty { opt.watchThreadId = v }
            case "--unwatch-thread":
                if let v = nextValue(), !v.isEmpty { opt.unwatchThreadId = v }
            case "--clear-thread":
                if let v = nextValue(), !v.isEmpty { opt.clearThreadId = v }
            case "--thread-id":
                if let v = nextValue(), !v.isEmpty { opt.threadId = v }
            case "--title":
                if let v = nextValue(), !v.isEmpty { opt.title = v }
            case "--project", "--context":
                if let v = nextValue(), !v.isEmpty { opt.project = v }
            case "--snippet":
                if let v = nextValue(), !v.isEmpty { opt.snippet = v }
            case "--waiting-for":
                if let v = nextValue(), !v.isEmpty { opt.waitingFor = v }
            case "--transcript-path":
                if let v = nextValue(), !v.isEmpty { opt.transcriptPath = v }
            case "--kind":
                if let v = nextValue(), let k = AlertKind(rawValue: v) { opt.kind = k }
            case "--sound":
                if let v = nextValue() {
                    let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if kSoundDisableValues.contains(trimmed.lowercased()) {
                        opt.disableSound = true
                        opt.soundName = nil
                    } else if !trimmed.isEmpty {
                        opt.disableSound = false
                        opt.soundName = trimmed
                    }
                }
            case "--no-sound":
                opt.disableSound = true
                opt.soundName = nil
            case "--idle-minutes":
                if let v = nextValue() {
                    let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if kIdleDisableValues.contains(trimmed.lowercased()) {
                        opt.disableIdleNotify = true
                        opt.idleMinutesOverride = nil
                    } else if let n = Int(trimmed), n >= 1 {
                        opt.disableIdleNotify = false
                        opt.idleMinutesOverride = Preferences.clampedIdleMinutes(n)
                    }
                }
            case "--no-idle-notify":
                opt.disableIdleNotify = true
                opt.idleMinutesOverride = nil
            case "--t3-cli":
                if let v = nextValue(), !v.isEmpty { opt.t3CLIPath = v }
            case "--snooze-unit-seconds":
                if let v = nextValue(), let n = Int(v), n > 0 { opt.snoozeScaleSeconds = n }
            case "--idle-unit-seconds":
                if let v = nextValue(), let n = Int(v), n > 0 { opt.idleScaleSeconds = n }
            default:
                break
            }
            i += 1
        }
        return opt
    }
}

// MARK: - Synchronized Queue & Process Store (Safe Before AppKit Init)

enum Store {
    static func withLock<T>(_ body: () -> T) -> T {
        let fd = open(kLockFilePath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        return body()
    }

    static func processPath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(cString: buffer)
    }

    static func isAgentNotifyProcess(_ pid: pid_t) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        guard let path = processPath(for: pid) else { return false }
        let myPath = processPath(for: getpid()) ?? CommandLine.arguments.first ?? ""
        let myName = (myPath as NSString).lastPathComponent
        return !myPath.isEmpty && (path == myPath || (path as NSString).lastPathComponent == myName)
    }

    static func readDaemonPIDUnlocked() -> pid_t? {
        let url = URL(fileURLWithPath: kPidFilePath)
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0,
              isAgentNotifyProcess(pid) else {
            return nil
        }
        return pid
    }

    static func processArguments(for pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // Skip exec_path and trailing NUL padding
        while idx < size && buffer[idx] != 0 { idx += 1 }
        while idx < size && buffer[idx] == 0 { idx += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        while idx < size && args.count < Int(argc) {
            let start = idx
            while idx < size && buffer[idx] != 0 { idx += 1 }
            if let s = String(bytes: buffer[start..<idx], encoding: .utf8) {
                args.append(s)
            }
            idx += 1
        }
        return args
    }

    static func isHelperInvocation(_ pid: pid_t) -> Bool {
        guard let args = processArguments(for: pid) else { return false }
        let helperFlags: Set<String> = [
            "--monitor",
            "--verify-and-enqueue",
            "--watch-thread",
            "--unwatch-thread",
            "--clear-thread",
            "--clear-all",
            "--detach",
            "--show-settings",
            "--set-idle-notify",
            "--set-idle-minutes",
            "--help",
            "-h",
        ]
        return args.contains { helperFlags.contains($0) }
    }

    static func findAllOtherDaemonsUnlocked(excluding: Set<pid_t>) -> [pid_t] {
        var found = Set<pid_t>()
        if let pid = readDaemonPIDUnlocked(), !excluding.contains(pid), !isHelperInvocation(pid) {
            found.insert(pid)
        }
        let estimated = proc_listallpids(nil, 0)
        if estimated > 0 {
            var pids = [pid_t](repeating: 0, count: Int(estimated) * 2)
            let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
            let count = Int(bytes) / MemoryLayout<pid_t>.stride
            for idx in 0..<count {
                let pid = pids[idx]
                guard pid > 0, !excluding.contains(pid) else { continue }
                if isAgentNotifyProcess(pid) && !isHelperInvocation(pid) {
                    found.insert(pid)
                }
            }
        }
        return Array(found)
    }

    static func writeDaemonPIDUnlocked(_ pid: pid_t) {
        let url = URL(fileURLWithPath: kPidFilePath)
        try? "\(pid)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    static func releaseDaemonPIDUnlocked(ifMatches pid: pid_t) {
        let url = URL(fileURLWithPath: kPidFilePath)
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let existing = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              existing == pid else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func loadQueueUnlocked() -> [QueueItem] {
        let url = URL(fileURLWithPath: kQueueFilePath)
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([QueueItem].self, from: data) else {
            return []
        }
        let cutoff = Date().timeIntervalSince1970 - kStaleItemTTL
        return sortItems(items.filter { $0.updatedAt >= cutoff })
    }

    static func saveQueueUnlocked(_ items: [QueueItem]) {
        let url = URL(fileURLWithPath: kQueueFilePath)
        let sorted = sortItems(items)
        if sorted.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        if let data = try? encoder.encode(sorted) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func sortItems(_ items: [QueueItem]) -> [QueueItem] {
        items.sorted { lhs, rhs in
            if lhs.kind.priority != rhs.kind.priority {
                return lhs.kind.priority < rhs.kind.priority
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    static func extractUserRequestIfWrapped(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let startRange = raw.range(of: "<user_request>"),
           let endRange = raw.range(of: "</user_request>", range: startRange.upperBound..<raw.endIndex) {
            return String(raw[startRange.upperBound..<endRange.lowerBound])
        }
        var cleaned = raw
        cleaned = cleaned.replacingOccurrences(
            of: "<t3_code_instructions>[\\s\\S]*?</t3_code_instructions>",
            with: " ",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: "<runtime_info>[\\s\\S]*?</runtime_info>",
            with: " ",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        return cleaned
    }

    static func sanitizeSingleLine(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength - 1)
        return String(collapsed[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func upsertFromCLI(
        _ opt: CLIOptions,
        idlePendingSince: TimeInterval? = nil
    ) -> (items: [QueueItem], existingDaemon: pid_t?) {
        withLock {
            var items = opt.resetQueue ? [] : loadQueueUnlocked()
            let now = Date().timeIntervalSince1970
            let id = opt.threadId.isEmpty ? "t3-default" : opt.threadId
            let cleanTitle = sanitizeSingleLine(opt.title, maxLength: 90)
            let cleanSnippet = sanitizeSingleLine(extractUserRequestIfWrapped(opt.snippet), maxLength: 90)
            let cleanProject = sanitizeSingleLine(opt.project, maxLength: 48)
            let cleanWaitingFor = opt.kind == .ready ? nil : sanitizeSingleLine(opt.waitingFor, maxLength: 220)

            if let idx = items.firstIndex(where: { $0.id == id }) {
                var existing = items[idx]
                existing.kind = opt.kind
                existing.updatedAt = now
                if let cleanTitle {
                    existing.title = cleanTitle
                    existing.titleResolved = true
                } else if !existing.titleResolved, let cleanSnippet {
                    existing.title = cleanSnippet
                }
                if let cleanProject { existing.project = cleanProject }
                if let cleanSnippet { existing.snippet = cleanSnippet }
                if let prov = opt.provider, !prov.isEmpty { existing.provider = prov }
                // Update waitingFor (clear when transitioning back to .ready)
                existing.waitingFor = opt.kind == .ready ? nil : (cleanWaitingFor ?? existing.waitingFor)
                // Clear cached lastMessage on new event so background fetch refreshes it
                existing.lastMessage = nil
                // A fresh event for this thread wakes it from any prior snooze
                existing.snoozeUntil = nil
                existing.isReminded = nil
                existing.idlePendingSince = idlePendingSince
                items[idx] = existing
            } else {
                let fallbackTitle = cleanTitle ?? cleanSnippet ?? cleanProject ?? "T3 Code Thread"
                let newItem = QueueItem(
                    id: id,
                    title: fallbackTitle,
                    project: cleanProject,
                    snippet: cleanSnippet,
                    kind: opt.kind,
                    updatedAt: now,
                    titleResolved: cleanTitle != nil,
                    lastMessage: nil,
                    waitingFor: cleanWaitingFor,
                    provider: opt.provider,
                    snoozeUntil: nil,
                    isReminded: nil,
                    idlePendingSince: idlePendingSince
                )
                items.append(newItem)
            }

            saveQueueUnlocked(items)
            let myPID = getpid()
            let daemon = readDaemonPIDUnlocked()
            let activeDaemon = (daemon != nil && daemon != myPID) ? daemon : nil
            return (sortItems(items), activeDaemon)
        }
    }

    static func activeItems(from items: [QueueItem]) -> [QueueItem] {
        items.filter { $0.snoozeUntil == nil && $0.idlePendingSince == nil }
    }

    static func snoozedItems(from items: [QueueItem]) -> [QueueItem] {
        items.filter { $0.snoozeUntil != nil }
    }

    static func idlePendingItems(from items: [QueueItem]) -> [QueueItem] {
        items.filter { $0.snoozeUntil == nil && $0.idlePendingSince != nil }
    }

    static func clearActiveItemsKeepingDeferred() -> [QueueItem] {
        withLock {
            let kept = loadQueueUnlocked().filter { $0.snoozeUntil != nil || $0.idlePendingSince != nil }
            saveQueueUnlocked(kept)
            return sortItems(kept)
        }
    }

    static func clearActiveAndIdlePendingKeepingSnoozed() -> [QueueItem] {
        withLock {
            let kept = loadQueueUnlocked().filter { $0.snoozeUntil != nil }
            saveQueueUnlocked(kept)
            return sortItems(kept)
        }
    }

    static func snoozeActiveItems(until fireAt: TimeInterval) -> [QueueItem] {
        withLock {
            var items = loadQueueUnlocked()
            for idx in items.indices where items[idx].snoozeUntil == nil && items[idx].idlePendingSince == nil {
                items[idx].snoozeUntil = fireAt
                items[idx].isReminded = nil
            }
            saveQueueUnlocked(items)
            return sortItems(items)
        }
    }

    static func removeItem(id: String) -> [QueueItem] {
        withLock {
            var items = loadQueueUnlocked()
            items.removeAll { $0.id == id }
            saveQueueUnlocked(items)
            return items
        }
    }

    static func clearAllItems() {
        withLock {
            saveQueueUnlocked([])
        }
    }

    static func readMonitorPIDUnlocked() -> pid_t? {
        let url = URL(fileURLWithPath: kMonitorPidFilePath)
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0,
              isAgentNotifyProcess(pid) else {
            return nil
        }
        return pid
    }

    static func writeMonitorPIDUnlocked(_ pid: pid_t) {
        let url = URL(fileURLWithPath: kMonitorPidFilePath)
        try? "\(pid)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    static func releaseMonitorPIDUnlocked(ifMatches pid: pid_t) {
        let url = URL(fileURLWithPath: kMonitorPidFilePath)
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let existing = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              existing == pid else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func loadWatchedUnlocked() -> [WatchedThread] {
        let url = URL(fileURLWithPath: kWatchFilePath)
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([WatchedThread].self, from: data) else {
            return []
        }
        let cutoff = Date().timeIntervalSince1970 - kMaxWatchTTL
        return items.filter { $0.startedAt >= cutoff }
    }

    static func saveWatchedUnlocked(_ items: [WatchedThread]) {
        let url = URL(fileURLWithPath: kWatchFilePath)
        if items.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        if let data = try? encoder.encode(items) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func claimExclusiveDaemon() {
        let myPID = getpid()
        let myPPID = getppid()
        withLock {
            var excluded: Set<pid_t> = [myPID, myPPID]
            if let monitorPID = readMonitorPIDUnlocked() {
                excluded.insert(monitorPID)
            }
            var others = findAllOtherDaemonsUnlocked(excluding: excluded)
            for pid in others {
                kill(pid, SIGTERM)
            }
            if !others.isEmpty {
                for _ in 0..<20 {
                    others = others.filter { kill($0, 0) == 0 }
                    if others.isEmpty { break }
                    usleep(10_000)
                }
                for pid in others {
                    kill(pid, SIGKILL)
                }
            }
            writeDaemonPIDUnlocked(myPID)
        }
    }

    static func releaseDaemonClaim() {
        let myPID = getpid()
        withLock {
            releaseDaemonPIDUnlocked(ifMatches: myPID)
        }
    }
}

// MARK: - Pre-AppKit Fast Paths (Clear / Signal Existing / Detach)

func spawnDetachedProcess(args: [String]) -> Bool {
    guard let executablePath = args.first else { return false }

    var fileActions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fileActions)
    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

    var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
    cArgs.append(nil)

    var pid: pid_t = 0
    let status = posix_spawn(&pid, executablePath, &fileActions, &attr, &cArgs, environ)

    for ptr in cArgs { free(ptr) }
    posix_spawn_file_actions_destroy(&fileActions)
    posix_spawnattr_destroy(&attr)

    return status == 0
}

func spawnDetachedDaemon(args: [String]) -> Never {
    Darwin.exit(spawnDetachedProcess(args: args) ? 0 : 1)
}

func runSimpleCLI(_ path: String, args: [String], timeout: TimeInterval = 2.0) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let outPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = FileHandle.nullDevice
    proc.standardInput = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        return nil
    }
    let deadline = Date().addingTimeInterval(timeout)
    while proc.isRunning && Date() < deadline {
        usleep(10_000)
    }
    if proc.isRunning {
        proc.terminate()
        return nil
    }
    guard proc.terminationStatus == 0 else { return nil }
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8)
}

func isT3RunningCLI() -> Bool {
    guard let out = runSimpleCLI("/usr/bin/lsappinfo", args: ["find", "bundleid=\(kT3BundleId)"]) else {
        return false
    }
    return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

func isT3FrontmostCLI() -> Bool {
    guard let frontASN = runSimpleCLI("/usr/bin/lsappinfo", args: ["front"])?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !frontASN.isEmpty,
          let info = runSimpleCLI("/usr/bin/lsappinfo", args: ["info", "-only", "bundleid", frontASN]) else {
        return false
    }
    return info.contains("\"\(kT3BundleId)\"")
}

func currentSystemIdleSeconds() -> TimeInterval {
    guard let anyEvent = CGEventType(rawValue: ~0) else { return 0 }
    // Use .hidSystemState so only hardware input (keyboard, mouse, trackpad, scroll)
    // resets idle time; .combinedSessionState also resets on synthetic WindowServer
    // events like mouseEntered/mouseExited when UI updates under a stationary cursor.
    let seconds = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyEvent)
    guard seconds.isFinite && seconds >= 0 else { return 0 }
    return seconds
}

func idlePendingActiveCancelWindow(forThreshold threshold: TimeInterval) -> TimeInterval {
    min(max(threshold, 1.0), 15 * 60.0)
}

func shouldCancelIdlePendingItem(
    _ item: QueueItem,
    lastActivity: TimeInterval,
    idleNow: TimeInterval,
    threshold: TimeInterval
) -> Bool {
    // Blocked alerts (approval/input/secret) should never be dropped just because the user
    // moved the mouse or typed in another thread; they clear once resolved or settled.
    guard item.kind == .ready,
          let since = item.idlePendingSince,
          idleNow < threshold else {
        return false
    }
    let cancelWindow = idlePendingActiveCancelWindow(forThreshold: threshold)
    return lastActivity > since + cancelWindow
}

enum EnqueueEligibility {
    case drop
    case enqueueActive
    case enqueueIdlePending(since: TimeInterval)
}

func evaluateEnqueueEligibility(
    opt: CLIOptions,
    now: TimeInterval = Date().timeIntervalSince1970
) -> EnqueueEligibility {
    if opt.forceShow {
        return .enqueueActive
    }
    guard isT3RunningCLI() else {
        return .drop
    }
    guard isT3FrontmostCLI() else {
        return .enqueueActive
    }
    let prefs = Preferences.load()
    guard opt.effectiveIdleNotifyEnabled(prefs: prefs) else {
        return .drop
    }
    let threshold = opt.effectiveIdleThresholdSeconds(prefs: prefs)
    if currentSystemIdleSeconds() >= threshold {
        return .enqueueActive
    }
    return .enqueueIdlePending(since: now)
}

func formatIdleMinutesLabel(_ minutes: Int) -> String {
    minutes == 1 ? "1 minute" : "\(minutes) minutes"
}

func printSettingsSummary(_ prefs: Preferences) {
    let idleStatus = prefs.notifyWhenIdle
        ? "enabled (after \(formatIdleMinutesLabel(prefs.idleMinutes)))"
        : "disabled (threshold: \(formatIdleMinutesLabel(prefs.idleMinutes)))"
    let soundStatus = prefs.soundEnabled ? "enabled (\(prefs.soundName))" : "muted (\(prefs.soundName))"
    print("Preferences (\(Preferences.fileURL.path)):")
    print("  Notify when idle in T3 Code: \(idleStatus)")
    print("  Notification sound:          \(soundStatus)")
    print("  Default reminder delay:      \(formatIdleMinutesLabel(prefs.remindMinutes))")
}

func printCLIHelp() {
    let bin = (CommandLine.arguments.first as NSString?)?.lastPathComponent ?? "agent-notify"
    print("""
    Usage: \(bin) [options]

    Settings:
      --show-settings               Show saved notification preferences
      --set-idle-notify on|off      Enable or disable notifications while T3 Code is open and idle
      --set-idle-minutes <N|off>    Set idle threshold in minutes (1–\(Preferences.maxIdleMinutes)) or 'off' to disable

    Runtime overrides:
      --idle-minutes <N|off>        Override idle threshold for this invocation (or 'off')
      --no-idle-notify              Disable idle notifications for this invocation
      --sound <name|off>            Override macOS system sound name (or 'off')
      --no-sound                    Disable sound for this invocation
      --clear-all                   Clear queued/snoozed alerts and stop running daemon/monitor
      -h, --help                    Show this help message
    """)
}

func isMonitorLocked() -> Bool {
    let fd = open(kMonitorLockFilePath, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return false }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        flock(fd, LOCK_UN)
        close(fd)
        return false
    }
    close(fd)
    return true
}

func runApprovalMonitorLoop(opt: CLIOptions) -> Never {
    let myPID = getpid()
    let execPath = CommandLine.arguments.first ?? kDefaultNotifyBinPath

    // Kernel-enforced single-instance lock held for the entire lifetime of the monitor
    let lockFD = open(kMonitorLockFilePath, O_CREAT | O_RDWR, 0o600)
    if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
        if lockFD >= 0 { close(lockFD) }
        Darwin.exit(0)
    }

    Store.withLock {
        Store.writeMonitorPIDUnlocked(myPID)
    }

    defer {
        Store.withLock {
            Store.releaseMonitorPIDUnlocked(ifMatches: myPID)
        }
        flock(lockFD, LOCK_UN)
        close(lockFD)
    }

    let inactiveStatuses: Set<String> = ["completed", "failed", "interrupted", "cancelled", "rolled_back", "idle"]

    while true {
        if !opt.forceShow && !isT3RunningCLI() {
            Store.withLock { Store.saveWatchedUnlocked([]) }
            break
        }

        let watched = Store.withLock { Store.loadWatchedUnlocked() }
        if watched.isEmpty {
            break
        }

        let now = Date().timeIntervalSince1970
        let t3Frontmost = opt.forceShow ? false : isT3FrontmostCLI()
        let prefs = Preferences.load()
        let idleNotifyEnabled = opt.effectiveIdleNotifyEnabled(prefs: prefs)
        let idleThreshold = opt.effectiveIdleThresholdSeconds(prefs: prefs)
        let idleNow = (t3Frontmost && idleNotifyEnabled) ? currentSystemIdleSeconds() : 0

        var updatedMap: [String: WatchedThread] = [:]
        for w in watched { updatedMap[w.id] = w }
        var toUnwatch = Set<String>()
        var toEnqueue: [(WatchedThread, T3ThreadShowResponse.ThreadInfo, TimeInterval?)] = []
        var toClearFromQueue = Set<String>()

        for w in watched {
            guard let info = fetchT3ThreadInfo(threadId: w.id, cliPath: opt.t3CLIPath) else {
                continue
            }

            if isThreadSuppressed(info) {
                if !w.lastNotifiedKey.isEmpty {
                    var nextW = w
                    nextW.lastNotifiedKey = ""
                    updatedMap[w.id] = nextW
                    toClearFromQueue.insert(w.id)
                }
                toUnwatch.insert(w.id)
                continue
            }

            let pending = info.pendingRequestCount ?? 0
            let status = info.status ?? ""

            if pending > 0 {
                let alertKey = "\(info.latestRunId ?? ""):\(info.itemCount ?? 0):\(pending)"
                if w.lastNotifiedKey != alertKey {
                    var nextW = w
                    nextW.lastNotifiedKey = alertKey
                    updatedMap[w.id] = nextW
                    if !t3Frontmost {
                        toEnqueue.append((nextW, info, nil))
                    } else if idleNotifyEnabled {
                        let pendingSince: TimeInterval? = (idleNow >= idleThreshold) ? nil : now
                        toEnqueue.append((nextW, info, pendingSince))
                    }
                }
                continue
            }

            // pending == 0: if we previously alerted on an approval for this thread, clear it!
            if !w.lastNotifiedKey.isEmpty {
                var nextW = w
                nextW.lastNotifiedKey = ""
                updatedMap[w.id] = nextW
                toClearFromQueue.insert(w.id)
            }

            // Auto-unwatch threads once they finish (after a 6s grace period for startup transitions)
            let age = now - w.startedAt
            if !isThreadActivelyGoing(info) && inactiveStatuses.contains(status) && age >= 6.0 {
                toUnwatch.insert(w.id)
            }
        }

        var shouldSignalDaemon = false
        var shouldLaunchDaemon = false

        Store.withLock {
            var currentWatched = Store.loadWatchedUnlocked()
            currentWatched.removeAll { toUnwatch.contains($0.id) }
            for idx in currentWatched.indices {
                if let patched = updatedMap[currentWatched[idx].id] {
                    currentWatched[idx].lastNotifiedKey = patched.lastNotifiedKey
                }
            }
            Store.saveWatchedUnlocked(currentWatched)

            if !toClearFromQueue.isEmpty || !toEnqueue.isEmpty {
                var queue = Store.loadQueueUnlocked()
                if !toClearFromQueue.isEmpty {
                    let beforeCount = queue.count
                    queue.removeAll { toClearFromQueue.contains($0.id) && ($0.kind == .approval || $0.kind == .input || $0.kind == .secret) }
                    if queue.count != beforeCount {
                        shouldSignalDaemon = true
                    }
                }
                for (w, info, pendingSince) in toEnqueue {
                    let resolvedTitle = Store.sanitizeSingleLine(info.title, maxLength: 90)
                        ?? w.snippet
                        ?? w.project
                        ?? "T3 Code Thread"
                    let pendingDetail = extractPendingActionFromTranscript(at: w.transcriptPath)
                    let item = QueueItem(
                        id: w.id,
                        title: resolvedTitle,
                        project: w.project,
                        snippet: w.snippet,
                        kind: .approval,
                        updatedAt: Date().timeIntervalSince1970,
                        titleResolved: info.title != nil,
                        lastMessage: nil,
                        waitingFor: pendingDetail,
                        provider: displayProviderName(info.providerInstanceId),
                        snoozeUntil: nil,
                        isReminded: nil,
                        idlePendingSince: pendingSince
                    )
                    if let idx = queue.firstIndex(where: { $0.id == w.id }) {
                        var merged = item
                        if merged.waitingFor == nil {
                            merged.waitingFor = queue[idx].waitingFor
                        }
                        queue[idx] = merged
                    } else {
                        queue.append(item)
                    }
                    shouldLaunchDaemon = true
                }
                Store.saveQueueUnlocked(queue)
            }

            if shouldLaunchDaemon || shouldSignalDaemon {
                if let daemonPID = Store.readDaemonPIDUnlocked() {
                    if kill(daemonPID, SIGUSR1) == 0 {
                        shouldLaunchDaemon = false
                    }
                }
            }
        }

        if shouldLaunchDaemon {
            var args = [execPath, "--daemon-child", "--t3-cli", opt.t3CLIPath]
            opt.appendForwardedFlags(to: &args)
            _ = spawnDetachedProcess(args: args)
        }

        let remaining = Store.withLock { Store.loadWatchedUnlocked() }
        if remaining.isEmpty {
            break
        }

        usleep(1_500_000)
    }

    Store.withLock {
        Store.releaseMonitorPIDUnlocked(ifMatches: myPID)
    }
    Darwin.exit(0)
}

func unwatchThread(_ threadId: String) {
    guard !threadId.isEmpty else { return }
    Store.withLock {
        var watched = Store.loadWatchedUnlocked()
        let before = watched.count
        watched.removeAll { $0.id == threadId }
        if watched.count != before {
            Store.saveWatchedUnlocked(watched)
        }
    }
}

func runVerifyAndEnqueue(opt initialOpt: CLIOptions, execPath: String) -> Never {
    var opt = initialOpt

    // Poll T3 Code briefly after Stop hook returns to confirm the thread actually finished
    // (as opposed to yielding for a background task, subagent, or Stop-hook continuation).
    let delaysMicros: [useconds_t] = [350_000, 650_000, 800_000, 800_000]
    var verified = false
    var cliFailures = 0

    for (attempt, delay) in delaysMicros.enumerated() {
        usleep(delay)

        if !opt.forceShow {
            if !isT3RunningCLI() {
                Darwin.exit(0)
            }
            if isT3FrontmostCLI() {
                let prefs = Preferences.load()
                if !opt.effectiveIdleNotifyEnabled(prefs: prefs) {
                    Darwin.exit(0)
                }
            }
        }

        guard let info = fetchT3ThreadInfo(threadId: opt.threadId, cliPath: opt.t3CLIPath) else {
            cliFailures += 1
            if cliFailures >= 2 {
                // CLI temporarily unavailable: fall back to enqueueing so notifications aren't lost.
                verified = true
                break
            }
            continue
        }

        if isThreadSuppressed(info) {
            unwatchThread(opt.threadId)
            Darwin.exit(0)
        }

        if (info.pendingRequestCount ?? 0) > 0 {
            opt.kind = .approval
            if let t = info.title, !t.isEmpty { opt.title = t }
            if let p = displayProviderName(info.providerInstanceId) { opt.provider = p }
            verified = true
            break
        }

        if isThreadActivelyGoing(info) {
            // Thread is still running (background task, subagent, delegated child, or resumed run).
            if attempt == delaysMicros.count - 1 {
                Darwin.exit(0)
            }
            continue
        }

        // Confirmed finished / waiting for user response.
        unwatchThread(opt.threadId)
        if let t = info.title, !t.isEmpty { opt.title = t }
        if let p = displayProviderName(info.providerInstanceId) { opt.provider = p }
        verified = true
        break
    }

    guard verified else {
        Darwin.exit(0)
    }

    let idlePendingSince: TimeInterval?
    switch evaluateEnqueueEligibility(opt: opt) {
    case .drop:
        Darwin.exit(0)
    case .enqueueActive:
        idlePendingSince = nil
    case .enqueueIdlePending(let since):
        idlePendingSince = since
    }

    let (_, existingDaemon) = Store.upsertFromCLI(opt, idlePendingSince: idlePendingSince)
    if let daemon = existingDaemon, !opt.resetQueue {
        if kill(daemon, SIGUSR1) == 0 {
            Darwin.exit(0)
        }
    }

    var daemonArgs = [execPath, "--daemon-child", "--t3-cli", opt.t3CLIPath]
    opt.appendForwardedFlags(to: &daemonArgs)
    spawnDetachedDaemon(args: daemonArgs)
}

func runPreAppKitDispatch() -> CLIOptions {
    let rawArgs = CommandLine.arguments
    let opt = CLIOptions.parse(rawArgs)
    let execPath = rawArgs.first ?? kDefaultNotifyBinPath

    if opt.showHelp {
        printCLIHelp()
        Darwin.exit(0)
    }

    if let err = opt.settingsParseError {
        fputs("Error: \(err)\n", stderr)
        Darwin.exit(2)
    }

    if opt.setIdleNotify != nil || opt.setIdleMinutes != nil || opt.showSettings {
        var prefs = Preferences.load()
        var mutated = false
        if let mins = opt.setIdleMinutes {
            prefs.idleMinutes = mins
            mutated = true
        }
        if let enabled = opt.setIdleNotify {
            prefs.notifyWhenIdle = enabled
            mutated = true
        }
        if mutated {
            prefs.save()
            if let daemon = Store.withLock({ Store.readDaemonPIDUnlocked() }) {
                _ = kill(daemon, SIGUSR1)
            }
        }
        printSettingsSummary(prefs)
        Darwin.exit(0)
    }

    if opt.runMonitor {
        runApprovalMonitorLoop(opt: opt)
    }

    if opt.verifyBeforeEnqueue {
        runVerifyAndEnqueue(opt: opt, execPath: execPath)
    }

    if opt.clearAll {
        let (daemon, monitor) = Store.withLock { () -> (pid_t?, pid_t?) in
            Store.saveQueueUnlocked([])
            Store.saveWatchedUnlocked([])
            return (Store.readDaemonPIDUnlocked(), Store.readMonitorPIDUnlocked())
        }
        if let daemon { kill(daemon, SIGTERM) }
        if let monitor { kill(monitor, SIGTERM) }
        Darwin.exit(0)
    }

    if let watchId = opt.watchThreadId {
        let execPath = rawArgs.first ?? kDefaultNotifyBinPath
        let (daemonToSignal, needMonitor) = Store.withLock { () -> (pid_t?, Bool) in
            var queue = Store.loadQueueUnlocked()
            let before = queue.count
            queue.removeAll { $0.id == watchId }
            let changedQueue = queue.count != before
            if changedQueue {
                Store.saveQueueUnlocked(queue)
            }

            var watched = Store.loadWatchedUnlocked()
            let now = Date().timeIntervalSince1970
            let cleanProject = Store.sanitizeSingleLine(opt.project, maxLength: 48)
            let cleanSnippet = Store.sanitizeSingleLine(Store.extractUserRequestIfWrapped(opt.snippet), maxLength: 90)
            let cleanTranscript = opt.transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let idx = watched.firstIndex(where: { $0.id == watchId }) {
                watched[idx].startedAt = now
                watched[idx].lastNotifiedKey = ""
                if let cleanProject { watched[idx].project = cleanProject }
                if let cleanSnippet { watched[idx].snippet = cleanSnippet }
                if let cleanTranscript, !cleanTranscript.isEmpty { watched[idx].transcriptPath = cleanTranscript }
            } else {
                watched.append(WatchedThread(
                    id: watchId,
                    project: cleanProject,
                    snippet: cleanSnippet,
                    transcriptPath: (cleanTranscript?.isEmpty == false) ? cleanTranscript : nil,
                    startedAt: now,
                    lastNotifiedKey: ""
                ))
            }
            Store.saveWatchedUnlocked(watched)

            let daemon = changedQueue ? Store.readDaemonPIDUnlocked() : nil
            let monitorAlive = isMonitorLocked()
            return (daemon, !monitorAlive)
        }

        if let daemon = daemonToSignal {
            kill(daemon, SIGUSR1)
        }
        if needMonitor {
            var mArgs = [execPath, "--monitor", "--t3-cli", opt.t3CLIPath]
            opt.appendForwardedFlags(to: &mArgs)
            _ = spawnDetachedProcess(args: mArgs)
        }
        Darwin.exit(0)
    }

    if let unwatchId = opt.unwatchThreadId {
        Store.withLock {
            var watched = Store.loadWatchedUnlocked()
            watched.removeAll { $0.id == unwatchId }
            Store.saveWatchedUnlocked(watched)
        }
        if opt.clearThreadId == nil && opt.threadId.isEmpty {
            Darwin.exit(0)
        }
    }

    if let clearId = opt.clearThreadId {
        let daemon = Store.withLock { () -> pid_t? in
            var items = Store.loadQueueUnlocked()
            items.removeAll { $0.id == clearId }
            Store.saveQueueUnlocked(items)
            return Store.readDaemonPIDUnlocked()
        }
        if let daemon {
            kill(daemon, SIGUSR1)
        }
        Darwin.exit(0)
    }

    if !rawArgs.contains("--daemon-child") {
        if !opt.forceShow {
            if !isT3RunningCLI() {
                Darwin.exit(0)
            }
            if isT3FrontmostCLI() {
                let prefs = Preferences.load()
                if !opt.effectiveIdleNotifyEnabled(prefs: prefs) {
                    Darwin.exit(0)
                }
            }
        }

        // For detached "ready" notifications on a real T3 Code thread, verify asynchronously
        // BEFORE enqueuing or waking an existing daemon so threads still running background
        // tasks / subagents never flash or enter the queue.
        if opt.detach && opt.kind == .ready && !opt.forceShow && isValidT3ThreadId(opt.threadId) {
            var verifyArgs = rawArgs.filter { $0 != "--detach" && $0 != "--reset" && $0 != "--unwatch-thread" }
            if let uIdx = rawArgs.firstIndex(of: "--unwatch-thread"), uIdx + 1 < rawArgs.count {
                let val = rawArgs[uIdx + 1]
                if let removeIdx = verifyArgs.firstIndex(of: val) {
                    verifyArgs.remove(at: removeIdx)
                }
            }
            verifyArgs.append("--verify-and-enqueue")
            spawnDetachedDaemon(args: verifyArgs)
        }

        let idlePendingSince: TimeInterval?
        switch evaluateEnqueueEligibility(opt: opt) {
        case .drop:
            Darwin.exit(0)
        case .enqueueActive:
            idlePendingSince = nil
        case .enqueueIdlePending(let since):
            idlePendingSince = since
        }

        let (_, existingDaemon) = Store.upsertFromCLI(opt, idlePendingSince: idlePendingSince)

        if let daemon = existingDaemon, !opt.resetQueue {
            if kill(daemon, SIGUSR1) == 0 {
                Darwin.exit(0)
            }
        }

        if opt.detach {
            var childArgs = rawArgs.filter { $0 != "--detach" && $0 != "--reset" && $0 != "--unwatch-thread" }
            if let uIdx = rawArgs.firstIndex(of: "--unwatch-thread"), uIdx + 1 < rawArgs.count {
                let val = rawArgs[uIdx + 1]
                if let removeIdx = childArgs.firstIndex(of: val) {
                    childArgs.remove(at: removeIdx)
                }
            }
            childArgs.append("--daemon-child")
            spawnDetachedDaemon(args: childArgs)
        }
    }

    return opt
}

let cliOptions = runPreAppKitDispatch()

// MARK: - Relative Time & T3 Thread Enrichment / Messaging

func isValidT3ThreadId(_ threadId: String) -> Bool {
    threadId.count >= 16 && threadId.range(of: "^(mcp:)?[0-9a-fA-F-]+$", options: .regularExpression) != nil
}

func displayProviderName(_ raw: String?) -> String? {
    guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    switch raw.lowercased() {
    case "claudeagent", "claude", "anthropic":
        return "Claude"
    case "codex", "openai":
        return "Codex"
    case "antigravity":
        return "Antigravity"
    default:
        return nil
    }
}

func relativeTimeString(from timestamp: TimeInterval, now: TimeInterval = Date().timeIntervalSince1970) -> String {
    let elapsed = max(0, Int(now - timestamp))
    if elapsed < 45 { return "just now" }
    let mins = elapsed / 60
    if mins < 60 { return "\(mins)m ago" }
    let hrs = mins / 60
    if hrs < 24 { return "\(hrs)h ago" }
    return "\(hrs / 24)d ago"
}

struct AnyJSONValue: Decodable, Sendable {
    init(from decoder: Decoder) throws {
        if var arr = try? decoder.unkeyedContainer() {
            while !arr.isAtEnd { _ = try? arr.decode(AnyJSONValue.self) }
        } else if let container = try? decoder.container(keyedBy: AnyCodingKey.self) {
            for key in container.allKeys { _ = try? container.decode(AnyJSONValue.self, forKey: key) }
        } else {
            _ = try? decoder.singleValueContainer()
        }
    }

    private struct AnyCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.intValue = intValue; self.stringValue = "\(intValue)" }
    }
}

struct T3ThreadShowResponse: Decodable, Sendable {
    struct ThreadInfo: Decodable, Sendable {
        let threadId: String?
        let title: String?
        let status: String?
        let providerInstanceId: String?
        let model: String?
        let latestRunId: String?
        let activeRunId: String?
        let itemCount: Int?
        let pendingRequestCount: Int?
        let settled: Bool?
        let archived: Bool?
        let snoozed: Bool?
        let blockedOnThreadWait: Bool?
        let pendingBackgroundTasks: [AnyJSONValue]?
    }
    struct ThreadMessage: Decodable, Sendable {
        let role: String?
        let runId: String?
        let text: String?
    }
    let thread: ThreadInfo?
    let messages: [ThreadMessage]?
}

func isThreadSuppressed(_ info: T3ThreadShowResponse.ThreadInfo) -> Bool {
    if info.settled == true || info.archived == true || info.snoozed == true {
        return true
    }
    if let status = info.status, kSuppressedStatuses.contains(status) {
        return true
    }
    return false
}

func isThreadActivelyGoing(_ info: T3ThreadShowResponse.ThreadInfo) -> Bool {
    if (info.pendingRequestCount ?? 0) > 0 {
        return false
    }
    if info.blockedOnThreadWait == true {
        return true
    }
    if let bg = info.pendingBackgroundTasks, !bg.isEmpty {
        return true
    }
    if let status = info.status, kActiveRunStatuses.contains(status) {
        return true
    }
    if let activeRun = info.activeRunId, !activeRun.isEmpty, info.status != "waiting" {
        return true
    }
    return false
}

func abbreviateHomePath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path == home { return "~" }
    if path.hasPrefix(home + "/") {
        return "~" + String(path.dropFirst(home.count))
    }
    return path
}

func decodeTranscriptArgString(_ raw: Any?) -> String? {
    guard let s = raw as? String else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
       let data = trimmed.data(using: .utf8),
       let decoded = try? JSONDecoder().decode(String.self, from: data) {
        return decoded
    }
    return trimmed
}

func formatPendingToolCall(name: String, args: [String: Any]?) -> String? {
    let lower = name.lowercased()
    let pathVal = decodeTranscriptArgString(args?["Path"] ?? args?["path"] ?? args?["file_path"] ?? args?["TargetFile"])
    let cmdVal = decodeTranscriptArgString(args?["CommandLine"] ?? args?["command"] ?? args?["cmd"])
    let summaryVal = decodeTranscriptArgString(args?["toolSummary"] ?? args?["description"])

    if lower.contains("edit_file") || lower.contains("replace_file") || lower == "edit" || lower == "multiedit" {
        if let pathVal, !pathVal.isEmpty {
            return Store.sanitizeSingleLine("Edit \(abbreviateHomePath(pathVal))", maxLength: 180)
        }
        return "Edit file"
    }
    if lower.contains("write_file") || lower == "write" {
        if let pathVal, !pathVal.isEmpty {
            return Store.sanitizeSingleLine("Write \(abbreviateHomePath(pathVal))", maxLength: 180)
        }
        return "Write file"
    }
    if lower.contains("delete_file") {
        if let pathVal, !pathVal.isEmpty {
            return Store.sanitizeSingleLine("Delete \(abbreviateHomePath(pathVal))", maxLength: 180)
        }
        return "Delete file"
    }
    if lower == "run_command" || lower == "bash" || lower == "shell" || lower == "exec_command" {
        if let cmdVal, !cmdVal.isEmpty {
            return Store.sanitizeSingleLine("Run: \(cmdVal)", maxLength: 180)
        }
        if let summaryVal, !summaryVal.isEmpty {
            return Store.sanitizeSingleLine("Run: \(summaryVal)", maxLength: 180)
        }
        return "Run command"
    }
    if lower.contains("request_secret") {
        let label = decodeTranscriptArgString(args?["label"])
        let reason = decodeTranscriptArgString(args?["reason"])
        if let label, !label.isEmpty {
            return Store.sanitizeSingleLine("Credential: \(label)", maxLength: 180)
        }
        if let reason, !reason.isEmpty {
            return Store.sanitizeSingleLine("Credential: \(reason)", maxLength: 180)
        }
        return "Credential requested"
    }
    if lower.contains("ask_question") || lower.contains("ask_user_question") || lower == "request_user_input" {
        if let q = decodeTranscriptArgString(args?["question"] ?? args?["prompt"]), !q.isEmpty {
            return Store.sanitizeSingleLine(q, maxLength: 180)
        }
        if let rawQuestions = decodeTranscriptArgString(args?["questions"]),
           let data = rawQuestions.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let firstQ = arr.first?["question"] as? String, !firstQ.isEmpty {
            return Store.sanitizeSingleLine(firstQ, maxLength: 180)
        }
        return "Question awaiting your answer"
    }
    if let summaryVal, !summaryVal.isEmpty {
        return Store.sanitizeSingleLine("\(name): \(summaryVal)", maxLength: 180)
    }
    if let pathVal, !pathVal.isEmpty {
        return Store.sanitizeSingleLine("\(name): \(abbreviateHomePath(pathVal))", maxLength: 180)
    }
    return Store.sanitizeSingleLine("Approve \(name)", maxLength: 180)
}

func extractPendingActionFromTranscript(at path: String?) -> String? {
    guard let path, !path.isEmpty,
          let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
        return nil
    }
    defer { try? handle.close() }

    let fileSize = (try? handle.seekToEnd()) ?? 0
    guard fileSize > 0 else { return nil }
    let readLen: UInt64 = min(fileSize, 96 * 1024)
    try? handle.seek(toOffset: fileSize - readLen)
    let data = (try? handle.readToEnd()) ?? Data()
    guard let text = String(data: data, encoding: .utf8) else { return nil }

    let lines = text.components(separatedBy: "\n")
    for rawLine in lines.reversed() {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("{"),
              let lineData = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let stepType = obj["type"] as? String else {
            continue
        }
        if stepType == "USER_INPUT" {
            return nil
        }
        if stepType == "PLANNER_RESPONSE",
           let toolCalls = obj["tool_calls"] as? [[String: Any]],
           !toolCalls.isEmpty {
            // Prefer the last non-bookkeeping tool call (e.g. skip update_steps if paired with edit_file)
            let preferred = toolCalls.last { call in
                let name = (call["name"] as? String ?? "").lowercased()
                return !name.isEmpty && name != "update_steps"
            } ?? toolCalls.last
            if let call = preferred, let name = call["name"] as? String, !name.isEmpty {
                let args = call["args"] as? [String: Any]
                return formatPendingToolCall(name: name, args: args)
            }
        }
    }
    return nil
}

func cleanMessageForDisplay(_ raw: String) -> String? {
    var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    // Convert markdown links [label](url) -> label so long file:// / t3-thread:// URLs don't clutter previews
    if let regex = try? NSRegularExpression(pattern: "\\[([^\\]\\n]+)\\]\\((?:file://|t3-thread://|https?://|/)[^)\\s]+\\)", options: []) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1")
    }
    // Collapse 3+ blank lines to 2
    text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    let maxChars = 6000
    if text.count > maxChars {
        let startIdx = text.index(text.endIndex, offsetBy: -(maxChars - 2))
        var tail = String(text[startIdx...])
        if let cut = tail.firstIndex(where: { $0 == "\n" || $0 == " " }) {
            tail = String(tail[tail.index(after: cut)...])
        }
        text = "… " + tail.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return text
}

func extractLastAssistantMessage(
    from messages: [T3ThreadShowResponse.ThreadMessage]?,
    kind: AlertKind,
    latestRunId: String?
) -> String? {
    guard let messages, !messages.isEmpty else { return nil }
    // Strictly assistant messages ONLY — never fall back to user messages.
    let assistantMessages = messages.filter { msg in
        msg.role == "assistant"
            && !(msg.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard !assistantMessages.isEmpty else { return nil }

    if kind != .ready {
        // When waiting for approval/input/secret, only show an assistant message from the current run.
        if let latestRunId, !latestRunId.isEmpty,
           let currentRunMsg = assistantMessages.last(where: { $0.runId == latestRunId }),
           let text = currentRunMsg.text {
            return cleanMessageForDisplay(text)
        }
        return nil
    }

    if let latestRunId, !latestRunId.isEmpty,
       let currentRunMsg = assistantMessages.last(where: { $0.runId == latestRunId }),
       let text = currentRunMsg.text {
        return cleanMessageForDisplay(text)
    }
    guard let text = assistantMessages.last?.text else { return nil }
    return cleanMessageForDisplay(text)
}

func fetchT3ThreadDetails(threadId: String, cliPath: String, messageCount: Int = 0) -> T3ThreadShowResponse? {
    guard isValidT3ThreadId(threadId),
          FileManager.default.isExecutableFile(atPath: cliPath) else {
        return nil
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: cliPath)
    proc.arguments = ["thread", "show", "--messages", "\(messageCount)", "--json", threadId]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    proc.standardInput = FileHandle.nullDevice

    do {
        try proc.run()
    } catch {
        return nil
    }

    let deadline = Date().addingTimeInterval(3.5)
    while proc.isRunning && Date() < deadline {
        usleep(20_000)
    }
    if proc.isRunning {
        proc.terminate()
        return nil
    }
    guard proc.terminationStatus == 0 else { return nil }

    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    return try? JSONDecoder().decode(T3ThreadShowResponse.self, from: data)
}

func fetchT3ThreadInfo(threadId: String, cliPath: String) -> T3ThreadShowResponse.ThreadInfo? {
    fetchT3ThreadDetails(threadId: threadId, cliPath: cliPath, messageCount: 0)?.thread
}

func sendT3ThreadReply(threadId: String, message: String, cliPath: String) -> (ok: Bool, error: String?) {
    guard isValidT3ThreadId(threadId) else {
        return (false, "This item isn't linked to a T3 Code thread.")
    }
    guard FileManager.default.isExecutableFile(atPath: cliPath) else {
        return (false, "T3 CLI not found.")
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: cliPath)
    proc.arguments = ["thread", "send", threadId, "-"]

    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return (false, "Failed to launch T3 CLI.")
    }

    if let data = message.data(using: .utf8) {
        inPipe.fileHandleForWriting.write(data)
    }
    try? inPipe.fileHandleForWriting.close()

    let deadline = Date().addingTimeInterval(12.0)
    while proc.isRunning && Date() < deadline {
        usleep(20_000)
    }
    if proc.isRunning {
        proc.terminate()
        return (false, "Timed out sending reply.")
    }

    if proc.terminationStatus == 0 {
        return (true, nil)
    }

    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    let errText = String(data: errData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if let errText, !errText.isEmpty {
        let single = Store.sanitizeSingleLine(errText, maxLength: 84) ?? "Couldn't send reply."
        return (false, single)
    }
    return (false, "Couldn't send reply (exit \(proc.terminationStatus)).")
}

// MARK: - Lightweight Markdown Formatting for Message Previews

func formatMessageAttributedString(_ text: String, isDark: Bool) -> NSAttributedString {
    let baseFont = NSFont.systemFont(ofSize: 12.2, weight: .regular)
    let boldFont = NSFont.systemFont(ofSize: 12.2, weight: .semibold)
    let headingFont = NSFont.systemFont(ofSize: 12.6, weight: .semibold)
    let codeFont = NSFont.monospacedSystemFont(ofSize: 11.4, weight: .regular)

    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 2.4
    paragraph.paragraphSpacing = 4.0

    let textColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.90 : 0.88)
    let codeColor = isDark ? NSColor(calibratedRed: 0.78, green: 0.88, blue: 1.0, alpha: 0.95) : NSColor(calibratedRed: 0.14, green: 0.28, blue: 0.56, alpha: 0.95)
    let codeBg = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)

    let result = NSMutableAttributedString()
    let lines = text.components(separatedBy: "\n")
    var inCodeBlock = false

    for rawLine in lines {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            inCodeBlock.toggle()
            continue
        }

        if result.length > 0 {
            result.append(NSAttributedString(string: "\n", attributes: [
                .font: baseFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]))
        }

        if inCodeBlock {
            result.append(NSAttributedString(string: rawLine, attributes: [
                .font: codeFont,
                .foregroundColor: codeColor,
                .backgroundColor: codeBg,
                .paragraphStyle: paragraph,
            ]))
            continue
        }

        var working = rawLine
        var lineFont = baseFont
        if working.hasPrefix("### ") {
            working = String(working.dropFirst(4))
            lineFont = headingFont
        } else if working.hasPrefix("## ") {
            working = String(working.dropFirst(3))
            lineFont = headingFont
        } else if working.hasPrefix("# ") {
            working = String(working.dropFirst(2))
            lineFont = headingFont
        } else if working.hasPrefix("- ") || working.hasPrefix("* ") {
            working = "• " + String(working.dropFirst(2))
        }

        // Parse inline **bold** and `code` tokens cleanly
        let tokenPattern = "(`[^`\\n]+`|\\*\\*[^*\\n]+\\*\\*)"
        if let regex = try? NSRegularExpression(pattern: tokenPattern, options: []) {
            let ns = working as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            let matches = regex.matches(in: working, options: [], range: fullRange)
            var cursor = 0
            for m in matches {
                if m.range.location > cursor {
                    let plain = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    result.append(NSAttributedString(string: plain, attributes: [
                        .font: lineFont,
                        .foregroundColor: textColor,
                        .paragraphStyle: paragraph,
                    ]))
                }
                let token = ns.substring(with: m.range)
                if token.hasPrefix("`") && token.hasSuffix("`") && token.count >= 2 {
                    let inner = String(token.dropFirst().dropLast())
                    result.append(NSAttributedString(string: inner, attributes: [
                        .font: codeFont,
                        .foregroundColor: codeColor,
                        .backgroundColor: codeBg,
                        .paragraphStyle: paragraph,
                    ]))
                } else if token.hasPrefix("**") && token.hasSuffix("**") && token.count >= 4 {
                    let inner = String(token.dropFirst(2).dropLast(2))
                    result.append(NSAttributedString(string: inner, attributes: [
                        .font: boldFont,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: paragraph,
                    ]))
                }
                cursor = m.range.location + m.range.length
            }
            if cursor < ns.length {
                let tail = ns.substring(from: cursor)
                result.append(NSAttributedString(string: tail, attributes: [
                    .font: lineFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph,
                ]))
            }
        } else {
            result.append(NSAttributedString(string: working, attributes: [
                .font: lineFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]))
        }
    }
    return result
}

// MARK: - Appearance Helpers

extension NSView {
    var isDarkMode: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

enum NeutralButtonPalette {
    // Action-bar secondary controls (Settings, Sound, Remind):
    // Pure neutral grays (zero color cast) with unbroken 1pt borders.
    // Dark mode hovers darker (subtle dark black); Light mode hovers subtle light gray.
    static func actionFill(dark: Bool, hovered: Bool, pressed: Bool, muted: Bool = false) -> NSColor {
        if dark {
            if pressed {
                return NSColor(white: 0.095, alpha: 0.94)
            } else if hovered {
                return NSColor(white: 0.135, alpha: 0.90)
            } else if muted {
                return NSColor(white: 0.175, alpha: 0.75)
            } else {
                return NSColor(white: 0.215, alpha: 0.86)
            }
        } else {
            if pressed {
                return NSColor(white: 0.865, alpha: 1.0)
            } else if hovered {
                return NSColor(white: 0.915, alpha: 1.0)
            } else if muted {
                return NSColor(white: 0.960, alpha: 1.0)
            } else {
                return .white
            }
        }
    }

    static func actionSegmentHoverFill(dark: Bool) -> NSColor {
        dark
            ? NSColor(white: 0.135, alpha: 0.90)
            : NSColor(white: 0.915, alpha: 1.0)
    }

    static func actionSegmentPressFill(dark: Bool) -> NSColor {
        dark
            ? NSColor(white: 0.095, alpha: 0.94)
            : NSColor(white: 0.865, alpha: 1.0)
    }

    static func actionBorder(dark: Bool, hovered: Bool, pressed: Bool, muted: Bool = false) -> NSColor {
        if dark {
            if pressed {
                return NSColor(white: 1.0, alpha: 0.16)
            } else if hovered {
                return NSColor(white: 1.0, alpha: 0.13)
            } else if muted {
                return NSColor(white: 1.0, alpha: 0.07)
            } else {
                return NSColor(white: 1.0, alpha: 0.10)
            }
        } else {
            if pressed {
                return NSColor(white: 0.0, alpha: 0.20)
            } else if hovered {
                return NSColor(white: 0.0, alpha: 0.15)
            } else if muted {
                return NSColor(white: 0.0, alpha: 0.08)
            } else {
                return NSColor(white: 0.0, alpha: 0.11)
            }
        }
    }

    // Inline Play preview button inside SoundMenuItemView (inverted/brighter against the dark hovered row)
    static func menuPlayFill(dark: Bool, hovered: Bool, pressed: Bool) -> NSColor {
        if dark {
            if pressed {
                return NSColor(white: 0.40, alpha: 1.0)
            } else if hovered {
                return NSColor(white: 0.34, alpha: 1.0)
            } else {
                return NSColor(white: 0.29, alpha: 1.0)
            }
        } else {
            if pressed {
                return NSColor(white: 0.91, alpha: 1.0)
            } else {
                return .white
            }
        }
    }

    static func menuPlayBorder(dark: Bool, hovered: Bool, pressed: Bool) -> NSColor {
        if dark {
            if pressed {
                return NSColor(white: 1.0, alpha: 0.24)
            } else if hovered {
                return NSColor(white: 1.0, alpha: 0.19)
            } else {
                return NSColor(white: 1.0, alpha: 0.14)
            }
        } else {
            if pressed {
                return NSColor(white: 0.0, alpha: 0.24)
            } else if hovered {
                return NSColor(white: 0.0, alpha: 0.19)
            } else {
                return NSColor(white: 0.0, alpha: 0.13)
            }
        }
    }

    static func divider(dark: Bool) -> NSColor {
        dark
            ? NSColor(white: 1.0, alpha: 0.12)
            : NSColor(white: 0.0, alpha: 0.11)
    }

    static func iconColor(dark: Bool, active: Bool, muted: Bool = false) -> NSColor {
        if dark {
            if muted {
                return active
                    ? NSColor(white: 0.78, alpha: 1.0)
                    : NSColor(white: 0.58, alpha: 1.0)
            }
            return active
                ? .white
                : NSColor(white: 0.85, alpha: 1.0)
        } else {
            if muted {
                return active
                    ? NSColor(white: 0.35, alpha: 1.0)
                    : NSColor(white: 0.58, alpha: 1.0)
            }
            return active
                ? NSColor(white: 0.08, alpha: 1.0)
                : NSColor(white: 0.20, alpha: 1.0)
        }
    }
}

@MainActor
final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class RoundedBorderOverlayView: NSView {
    var cornerRadius: CGFloat = 8
    var borderWidth: CGFloat = 1.0
    var strokeColor: NSColor = .clear {
        didSet { needsDisplay = true }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let inset = borderWidth / 2.0
        let rect = bounds.insetBy(dx: inset, dy: inset)
        guard rect.width > 0, rect.height > 0 else { return }
        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: max(0, cornerRadius - inset),
            yRadius: max(0, cornerRadius - inset)
        )
        path.lineWidth = borderWidth
        strokeColor.setStroke()
        path.stroke()
    }
}

@MainActor
final class FirstMouseTextView: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - Custom Modern macOS Controls

@MainActor
final class PillButton: NSView {
    enum Style {
        case primary
        case ghost
    }

    private let style: Style
    private let label = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var onClick: (() -> Void)?

    var title: String {
        didSet {
            label.stringValue = title
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    init(title: String, style: Style) {
        self.title = title
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        label.stringValue = title
        label.font = style == .primary
            ? NSFont.systemFont(ofSize: 13, weight: .semibold)
            : NSFont.systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let horizontalPad: CGFloat = style == .primary ? 14 : 11
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPad),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPad),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        if wasPressed && inside { onClick?() }
    }

    private func updateAppearance() {
        guard let layer else { return }
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .primary:
                let base = NSColor.controlAccentColor
                let fill: NSColor
                if isPressed {
                    fill = base.blended(withFraction: 0.18, of: .black) ?? base
                } else if isHovered {
                    fill = base.blended(withFraction: 0.10, of: .white) ?? base
                } else {
                    fill = base
                }
                layer.backgroundColor = fill.cgColor
                layer.borderWidth = 0.5
                layer.borderColor = NSColor.white.withAlphaComponent(dark ? 0.18 : 0.14).cgColor
                label.textColor = .white

            case .ghost:
                let fill: NSColor
                if isPressed {
                    fill = dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)
                } else if isHovered {
                    fill = dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)
                } else {
                    fill = .clear
                }
                layer.backgroundColor = fill.cgColor
                layer.borderWidth = 0
                label.textColor = isHovered ? .labelColor : .secondaryLabelColor
            }
        }
    }
}

@MainActor
final class SplitRemindButton: NSView {
    private let clipContainer = NSView()
    private let borderOverlay = RoundedBorderOverlayView()
    private let mainSegment = NSView()
    private let divider = NSView()
    private let chevronSegment = NSView()

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()

    private var mainTracking: NSTrackingArea?
    private var chevronTracking: NSTrackingArea?

    private var hoveredSegment: Segment? = nil
    private var pressedSegment: Segment? = nil
    private var menuOpen = false

    private enum Segment { case main, chevron }

    var selectedMinutes: Int {
        didSet { updateLabel() }
    }

    var onRemind: ((Int) -> Void)?
    var onSelectMinutes: ((Int) -> Void)?

    init(selectedMinutes: Int) {
        self.selectedMinutes = selectedMinutes
        super.init(frame: .zero)
        wantsLayer = true

        clipContainer.wantsLayer = true
        clipContainer.layer?.cornerRadius = 8
        clipContainer.layer?.masksToBounds = true
        clipContainer.translatesAutoresizingMaskIntoConstraints = false

        borderOverlay.cornerRadius = 8
        borderOverlay.borderWidth = 1.0
        borderOverlay.translatesAutoresizingMaskIntoConstraints = false

        mainSegment.wantsLayer = true
        mainSegment.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        chevronSegment.wantsLayer = true
        chevronSegment.translatesAutoresizingMaskIntoConstraints = false

        addSubview(clipContainer)
        clipContainer.addSubview(mainSegment)
        clipContainer.addSubview(divider)
        clipContainer.addSubview(chevronSegment)
        addSubview(borderOverlay)

        if let clockImg = NSImage(systemSymbolName: "clock", accessibilityDescription: "Remind") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
            iconView.image = clockImg.withSymbolConfiguration(cfg)
        }
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byClipping
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        mainSegment.addSubview(iconView)
        mainSegment.addSubview(titleLabel)

        if let chevImg = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Choose reminder delay") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            chevronView.image = chevImg.withSymbolConfiguration(cfg)
        }
        chevronView.contentTintColor = .secondaryLabelColor
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronSegment.addSubview(chevronView)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),

            clipContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipContainer.topAnchor.constraint(equalTo: topAnchor),
            clipContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            borderOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            borderOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            borderOverlay.topAnchor.constraint(equalTo: topAnchor),
            borderOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            mainSegment.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            mainSegment.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            mainSegment.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),

            iconView.leadingAnchor.constraint(equalTo: mainSegment.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: mainSegment.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: mainSegment.trailingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: mainSegment.centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: mainSegment.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 16),
            divider.centerYAnchor.constraint(equalTo: clipContainer.centerYAnchor),

            chevronSegment.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            chevronSegment.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),
            chevronSegment.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            chevronSegment.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),
            chevronSegment.widthAnchor.constraint(equalToConstant: 26),

            chevronView.centerXAnchor.constraint(equalTo: chevronSegment.centerXAnchor),
            chevronView.centerYAnchor.constraint(equalTo: chevronSegment.centerYAnchor),
        ])

        updateLabel()
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    private func updateLabel() {
        titleLabel.stringValue = "Remind in \(selectedMinutes) min"
        invalidateIntrinsicContentSize()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = mainTracking { removeTrackingArea(t) }
        if let t = chevronTracking { removeTrackingArea(t) }

        mainTracking = NSTrackingArea(
            rect: mainSegment.frame,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: ["segment": "main"]
        )
        chevronTracking = NSTrackingArea(
            rect: chevronSegment.frame,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: ["segment": "chevron"]
        )
        if let t = mainTracking { addTrackingArea(t) }
        if let t = chevronTracking { addTrackingArea(t) }
    }

    override func layout() {
        super.layout()
        updateTrackingAreas()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        if let seg = event.trackingArea?.userInfo?["segment"] as? String {
            hoveredSegment = seg == "chevron" ? .chevron : .main
            updateAppearance()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let seg = event.trackingArea?.userInfo?["segment"] as? String {
            let exiting: Segment = seg == "chevron" ? .chevron : .main
            if hoveredSegment == exiting { hoveredSegment = nil }
            if pressedSegment == exiting { pressedSegment = nil }
            updateAppearance()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if chevronSegment.frame.contains(pt) {
            pressedSegment = .chevron
            updateAppearance()
            showOptionsMenu()
        } else if mainSegment.frame.contains(pt) {
            pressedSegment = .main
            updateAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let wasMain = pressedSegment == .main
        pressedSegment = nil
        updateAppearance()
        if wasMain && mainSegment.frame.contains(pt) {
            onRemind?(selectedMinutes)
        }
    }

    private func showOptionsMenu() {
        let menu = NSMenu(title: "Remind In")
        menu.font = NSFont.systemFont(ofSize: 13)

        for mins in Preferences.allowedMinutes {
            let item = NSMenuItem(
                title: "In \(mins) minutes",
                action: #selector(handleMenuSelection(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = mins
            item.state = (mins == selectedMinutes) ? .on : .off
            menu.addItem(item)
        }

        menuOpen = true
        updateAppearance()

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)

        menuOpen = false
        pressedSegment = nil
        hoveredSegment = nil
        updateAppearance()
    }

    @objc private func handleMenuSelection(_ sender: NSMenuItem) {
        let mins = sender.tag
        selectedMinutes = mins
        onSelectMinutes?(mins)
    }

    private func updateAppearance() {
        let dark = isDarkMode
        let anyPressed = pressedSegment != nil || menuOpen
        let anyHovered = hoveredSegment != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            clipContainer.layer?.backgroundColor = NeutralButtonPalette.actionFill(dark: dark, hovered: false, pressed: false).cgColor
            borderOverlay.strokeColor = NeutralButtonPalette.actionBorder(dark: dark, hovered: anyHovered, pressed: anyPressed)
            divider.layer?.backgroundColor = NeutralButtonPalette.divider(dark: dark).cgColor

            if pressedSegment == .main {
                mainSegment.layer?.backgroundColor = NeutralButtonPalette.actionSegmentPressFill(dark: dark).cgColor
            } else if hoveredSegment == .main {
                mainSegment.layer?.backgroundColor = NeutralButtonPalette.actionSegmentHoverFill(dark: dark).cgColor
            } else {
                mainSegment.layer?.backgroundColor = NSColor.clear.cgColor
            }

            if pressedSegment == .chevron || menuOpen {
                chevronSegment.layer?.backgroundColor = NeutralButtonPalette.actionSegmentPressFill(dark: dark).cgColor
            } else if hoveredSegment == .chevron {
                chevronSegment.layer?.backgroundColor = NeutralButtonPalette.actionSegmentHoverFill(dark: dark).cgColor
            } else {
                chevronSegment.layer?.backgroundColor = NSColor.clear.cgColor
            }

            iconView.contentTintColor = NeutralButtonPalette.iconColor(dark: dark, active: hoveredSegment == .main || pressedSegment == .main)
            titleLabel.textColor = NeutralButtonPalette.iconColor(dark: dark, active: hoveredSegment == .main || pressedSegment == .main)
            chevronView.contentTintColor = NeutralButtonPalette.iconColor(dark: dark, active: hoveredSegment == .chevron || pressedSegment == .chevron || menuOpen)
        }
    }
}

@MainActor
final class SoundMenuItemView: NSView {
    let soundName: String
    let isSelected: Bool
    var onSelect: ((String) -> Void)?
    var onPreview: ((String) -> Void)?

    private let checkView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?

    private var isRowHovered = false
    private var isPlayHovered = false
    private var isPlayPressed = false

    init(soundName: String, isSelected: Bool) {
        self.soundName = soundName
        self.isSelected = isSelected
        super.init(frame: NSRect(x: 0, y: 0, width: 210, height: 26))
        autoresizingMask = [.width]

        if let checkImg = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            checkView.image = checkImg.withSymbolConfiguration(cfg)
        }
        checkView.isHidden = !isSelected
        addSubview(checkView)

        titleLabel.stringValue = soundName
        titleLabel.font = NSFont.systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        toolTip = "Click to select \(soundName), or click the play button to preview"
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var playButtonRect: NSRect {
        let w: CGFloat = 26
        let h: CGFloat = 20
        return NSRect(
            x: max(bounds.width - 9 - w, 120),
            y: round((bounds.height - h) / 2),
            width: w,
            height: h
        )
    }

    private var playHitRect: NSRect {
        playButtonRect.insetBy(dx: -2, dy: -2)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        checkView.frame = NSRect(x: 11, y: round((h - 13) / 2), width: 13, height: 13)
        let playRect = playButtonRect
        let labelX: CGFloat = 28
        let labelW = max(60, playRect.minX - labelX - 6)
        titleLabel.frame = NSRect(x: labelX, y: round((h - 17) / 2), width: labelW, height: 17)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isRowHovered = false
        isPlayHovered = false
        isPlayPressed = false
        updateColors()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        isRowHovered = true
        isPlayHovered = playHitRect.contains(pt)
        updateColors()
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nowPlayHovered = playHitRect.contains(pt)
        if !isRowHovered || nowPlayHovered != isPlayHovered {
            isRowHovered = true
            isPlayHovered = nowPlayHovered
            updateColors()
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        isRowHovered = false
        isPlayHovered = false
        isPlayPressed = false
        updateColors()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if playHitRect.contains(pt) {
            isPlayPressed = true
            isPlayHovered = true
            updateColors()
            needsDisplay = true
            onPreview?(soundName)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if playHitRect.contains(pt) {
            if !isPlayPressed {
                onPreview?(soundName)
            }
            isPlayPressed = false
            updateColors()
            needsDisplay = true
            return
        }
        isPlayPressed = false
        if bounds.contains(pt) {
            var rootMenu = enclosingMenuItem?.menu
            while let parent = rootMenu?.supermenu {
                rootMenu = parent
            }
            rootMenu?.cancelTracking()
            onSelect?(soundName)
        }
    }

    private func updateColors() {
        let dark = isDarkMode
        if isRowHovered {
            let fg = dark
                ? NSColor.white
                : NSColor(srgbRed: 0.078, green: 0.082, blue: 0.094, alpha: 1.0)
            checkView.contentTintColor = fg
            titleLabel.textColor = fg
        } else {
            checkView.contentTintColor = .labelColor
            titleLabel.textColor = .labelColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkMode

        if isRowHovered {
            let bgRect = bounds.insetBy(dx: 5, dy: 1)
            let rowPath = NSBezierPath(roundedRect: bgRect, xRadius: 5.5, yRadius: 5.5)
            let rowFill = dark
                ? NSColor(srgbRed: 0.133, green: 0.137, blue: 0.153, alpha: 0.72)
                : NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.048)
            rowFill.setFill()
            rowPath.fill()
        }

        let playFill = NeutralButtonPalette.menuPlayFill(dark: dark, hovered: isPlayHovered, pressed: isPlayPressed)
        let playBorder = NeutralButtonPalette.menuPlayBorder(dark: dark, hovered: isPlayHovered, pressed: isPlayPressed)
        let iconColor = NeutralButtonPalette.iconColor(dark: dark, active: isPlayHovered || isPlayPressed)

        let playRect = playButtonRect
        let pPath = NSBezierPath(roundedRect: playRect, xRadius: 5.5, yRadius: 5.5)
        playFill.setFill()
        pPath.fill()

        let strokePath = NSBezierPath(roundedRect: playRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.0, yRadius: 5.0)
        strokePath.lineWidth = 1.0
        playBorder.setStroke()
        strokePath.stroke()

        if let baseImg = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Preview \(soundName)") {
            let sizeCfg = NSImage.SymbolConfiguration(pointSize: 9.0, weight: .semibold)
            let colorCfg = NSImage.SymbolConfiguration(paletteColors: [iconColor])
            let img = baseImg.withSymbolConfiguration(sizeCfg.applying(colorCfg)) ?? baseImg
            let imgSize = img.size
            let drawRect = NSRect(
                x: playRect.minX + (playRect.width - imgSize.width) / 2.0,
                y: playRect.minY + (playRect.height - imgSize.height) / 2.0,
                width: imgSize.width,
                height: imgSize.height
            )
            img.draw(in: drawRect)
        }
    }
}

@MainActor
final class SoundToggleButton: NSView {
    private let iconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var menuOpen = false

    var isSoundEnabled: Bool {
        didSet { updateAppearance() }
    }
    var selectedSoundName: String {
        didSet { updateAppearance() }
    }

    var onToggle: (() -> Void)?
    var onSelectSound: ((String) -> Void)?
    var onPreviewSound: ((String) -> Void)?

    init(isSoundEnabled: Bool, selectedSoundName: String) {
        self.isSoundEnabled = isSoundEnabled
        self.selectedSoundName = selectedSoundName
        super.init(frame: .zero)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.button)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            showSoundMenu()
            return
        }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        if wasPressed && inside {
            onToggle?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        showSoundMenu()
    }

    private func showSoundMenu() {
        let menu = NSMenu(title: "Notification Sound")
        menu.font = NSFont.systemFont(ofSize: 13)

        let toggleTitle = isSoundEnabled ? "Mute Notification Sound" : "Enable Notification Sound"
        let toggleItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(handleToggleMenuItem(_:)),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())

        let sounds = Preferences.availableSystemSounds()
        for name in sounds {
            let item = NSMenuItem()
            let row = SoundMenuItemView(
                soundName: name,
                isSelected: isSoundEnabled && name == selectedSoundName
            )
            row.onSelect = { [weak self] chosen in
                self?.onSelectSound?(chosen)
            }
            row.onPreview = { [weak self] previewName in
                self?.onPreviewSound?(previewName)
            }
            item.view = row
            menu.addItem(item)
        }

        menuOpen = true
        updateAppearance()

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)

        menuOpen = false
        isPressed = false
        isHovered = false
        updateAppearance()
    }

    @objc private func handleToggleMenuItem(_ sender: NSMenuItem) {
        onToggle?()
    }

    private func updateAppearance() {
        let dark = isDarkMode
        let symbolName = isSoundEnabled ? "bell.fill" : "bell.slash"
        let label = isSoundEnabled
            ? "Mute notification sound (\(selectedSoundName))"
            : "Enable notification sound"
        setAccessibilityLabel(label)
        toolTip = isSoundEnabled
            ? "Notification sound: \(selectedSoundName) (click to mute, right-click to change)"
            : "Notification sound muted (click to enable, right-click to change)"

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: label) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                iconView.image = img.withSymbolConfiguration(cfg)
            }

            let active = isPressed || menuOpen
            let muted = !isSoundEnabled
            iconView.contentTintColor = NeutralButtonPalette.iconColor(
                dark: dark,
                active: isHovered || active,
                muted: muted
            )
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkMode
        let active = isPressed || menuOpen
        let muted = !isSoundEnabled
        let fill = NeutralButtonPalette.actionFill(dark: dark, hovered: isHovered, pressed: active, muted: muted)
        let border = NeutralButtonPalette.actionBorder(dark: dark, hovered: isHovered, pressed: active, muted: muted)

        let fillPath = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        fill.setFill()
        fillPath.fill()

        let strokePath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        strokePath.lineWidth = 1.0
        border.setStroke()
        strokePath.stroke()
    }
}

@MainActor
final class SettingsButton: NSView {
    private let iconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var menuOpen = false

    var isIdleNotifyEnabled: Bool {
        didSet { updateAppearance() }
    }
    var selectedIdleMinutes: Int {
        didSet { updateAppearance() }
    }
    var isSoundEnabled: Bool {
        didSet { updateAppearance() }
    }
    var selectedSoundName: String {
        didSet { updateAppearance() }
    }

    var onToggleIdleNotify: (() -> Void)?
    var onSelectIdleMinutes: ((Int) -> Void)?
    var onRequestCustomIdleMinutes: (() -> Void)?
    var onToggleSound: (() -> Void)?
    var onSelectSound: ((String) -> Void)?
    var onPreviewSound: ((String) -> Void)?

    init(
        isIdleNotifyEnabled: Bool,
        selectedIdleMinutes: Int,
        isSoundEnabled: Bool,
        selectedSoundName: String
    ) {
        self.isIdleNotifyEnabled = isIdleNotifyEnabled
        self.selectedIdleMinutes = selectedIdleMinutes
        self.isSoundEnabled = isSoundEnabled
        self.selectedSoundName = selectedSoundName
        super.init(frame: .zero)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.button)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
        showSettingsMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        showSettingsMenu()
    }

    private func makeSectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func showSettingsMenu() {
        let menu = NSMenu(title: "Settings")
        menu.font = NSFont.systemFont(ofSize: 13)

        menu.addItem(makeSectionHeader("When \(kT3AppName) Is Open"))

        let idleToggle = NSMenuItem(
            title: "Notify when computer is idle",
            action: #selector(handleToggleIdleNotify(_:)),
            keyEquivalent: ""
        )
        idleToggle.target = self
        idleToggle.state = isIdleNotifyEnabled ? .on : .off
        menu.addItem(idleToggle)

        menu.addItem(.separator())
        menu.addItem(makeSectionHeader("Idle Time Threshold"))

        var minuteOptions = Preferences.idleMinutePresets
        let isCustomPreset = !minuteOptions.contains(selectedIdleMinutes)
        if isCustomPreset {
            minuteOptions.append(selectedIdleMinutes)
            minuteOptions.sort()
        }

        for mins in minuteOptions {
            let suffix = (isCustomPreset && mins == selectedIdleMinutes) ? " (Custom)" : ""
            let item = NSMenuItem(
                title: "After \(formatIdleMinutesLabel(mins))\(suffix)",
                action: #selector(handleSelectIdleMinutes(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = mins
            item.state = (isIdleNotifyEnabled && mins == selectedIdleMinutes) ? .on : .off
            menu.addItem(item)
        }

        let customItem = NSMenuItem(
            title: "Custom…",
            action: #selector(handleCustomIdleMinutes(_:)),
            keyEquivalent: ""
        )
        customItem.target = self
        menu.addItem(customItem)

        menu.addItem(.separator())

        let soundParent = NSMenuItem(title: "Notification Sound", action: nil, keyEquivalent: "")
        let soundSubmenu = NSMenu(title: "Notification Sound")
        soundSubmenu.font = NSFont.systemFont(ofSize: 13)

        let soundToggle = NSMenuItem(
            title: isSoundEnabled ? "Mute Notification Sound" : "Enable Notification Sound",
            action: #selector(handleToggleSound(_:)),
            keyEquivalent: ""
        )
        soundToggle.target = self
        soundSubmenu.addItem(soundToggle)
        soundSubmenu.addItem(.separator())

        let sounds = Preferences.availableSystemSounds()
        for name in sounds {
            let item = NSMenuItem()
            let row = SoundMenuItemView(
                soundName: name,
                isSelected: isSoundEnabled && name == selectedSoundName
            )
            row.onSelect = { [weak self] chosen in
                self?.onSelectSound?(chosen)
            }
            row.onPreview = { [weak self] previewName in
                self?.onPreviewSound?(previewName)
            }
            item.view = row
            soundSubmenu.addItem(item)
        }
        soundParent.submenu = soundSubmenu
        menu.addItem(soundParent)

        menuOpen = true
        updateAppearance()

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)

        menuOpen = false
        isPressed = false
        isHovered = false
        updateAppearance()
    }

    @objc private func handleToggleIdleNotify(_ sender: NSMenuItem) {
        onToggleIdleNotify?()
    }

    @objc private func handleSelectIdleMinutes(_ sender: NSMenuItem) {
        guard sender.tag >= Preferences.minIdleMinutes else { return }
        onSelectIdleMinutes?(sender.tag)
    }

    @objc private func handleCustomIdleMinutes(_ sender: NSMenuItem) {
        onRequestCustomIdleMinutes?()
    }

    @objc private func handleToggleSound(_ sender: NSMenuItem) {
        onToggleSound?()
    }

    private func updateAppearance() {
        let dark = isDarkMode
        let label = "Notification settings"
        setAccessibilityLabel(label)
        if isIdleNotifyEnabled {
            toolTip = "Settings — Notify while \(kT3AppName) is open after \(formatIdleMinutesLabel(selectedIdleMinutes)) idle"
        } else {
            toolTip = "Settings — Idle notifications while \(kT3AppName) is open: off"
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let img = NSImage(systemSymbolName: "gearshape", accessibilityDescription: label) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                iconView.image = img.withSymbolConfiguration(cfg)
            }

            let active = isPressed || menuOpen
            iconView.contentTintColor = NeutralButtonPalette.iconColor(
                dark: dark,
                active: isHovered || active
            )
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkMode
        let active = isPressed || menuOpen
        let fill = NeutralButtonPalette.actionFill(dark: dark, hovered: isHovered, pressed: active)
        let border = NeutralButtonPalette.actionBorder(dark: dark, hovered: isHovered, pressed: active)

        let fillPath = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        fill.setFill()
        fillPath.fill()

        let strokePath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        strokePath.lineWidth = 1.0
        border.setStroke()
        strokePath.stroke()
    }
}

// MARK: - Inline Message Preview & Reply Composer

@MainActor
final class SendIconButton: NSView {
    private let iconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var isEnabled: Bool = false {
        didSet { updateAppearance() }
    }
    var isSending: Bool = false {
        didSet { updateAppearance() }
    }
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.button)
        setAccessibilityLabel("Send reply")
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled && !isSending else { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        if wasPressed && inside && isEnabled && !isSending {
            onClick?()
        }
    }

    private func updateAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let symbolName = isSending ? "ellipsis" : "arrow.up"
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Send") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                iconView.image = img.withSymbolConfiguration(cfg)
            }
            if isSending {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
                iconView.contentTintColor = .white
            } else if isEnabled {
                let base = NSColor.controlAccentColor
                let bg: NSColor
                if isPressed {
                    bg = base.blended(withFraction: 0.18, of: .black) ?? base
                } else if isHovered {
                    bg = base.blended(withFraction: 0.10, of: .white) ?? base
                } else {
                    bg = base
                }
                layer?.backgroundColor = bg.cgColor
                iconView.contentTintColor = .white
            } else {
                layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)).cgColor
                iconView.contentTintColor = .tertiaryLabelColor
            }
        }
    }
}

@MainActor
final class ReplyTextView: NSTextView {
    var threadId: String = ""
    var placeholderText: String = "Reply to thread…" {
        didSet { needsDisplay = true }
    }
    var onTextChanged: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKey()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChanged?(string)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if event.modifierFlags.contains(.shift) {
                insertNewline(nil)
            } else {
                onSubmit?()
            }
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 12.5),
                .foregroundColor: NSColor.placeholderTextColor,
            ]
            let inset = textContainerInset
            let pt = NSPoint(x: inset.width + 2, y: inset.height)
            (placeholderText as NSString).draw(at: pt, withAttributes: attrs)
        }
    }
}

// MARK: - Thicker, Smooth Custom Scrollbar & Nested ScrollView

@MainActor
final class SmoothThickScroller: NSScroller {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isDraggingThumb = false

    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override class func scrollerWidth(
        for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style
    ) -> CGFloat {
        return 14
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingThumb = true
        needsDisplay = true
        super.mouseDown(with: event)
        isDraggingThumb = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawKnobSlot(in: bounds, highlight: false)
        drawKnob()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        let dark = isDarkMode
        let trackAlpha: CGFloat
        if isDraggingThumb {
            trackAlpha = dark ? 0.11 : 0.08
        } else if isHovered {
            trackAlpha = dark ? 0.08 : 0.055
        } else {
            trackAlpha = dark ? 0.035 : 0.025
        }
        let trackColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(trackAlpha)
        let insetRect = slotRect.insetBy(dx: 2.5, dy: 4.0)
        guard insetRect.width > 1, insetRect.height > 2 else { return }
        let path = NSBezierPath(roundedRect: insetRect, xRadius: insetRect.width / 2, yRadius: insetRect.width / 2)
        trackColor.setFill()
        path.fill()
    }

    override func drawKnob() {
        var knobRect = rect(for: .knob)
        guard knobRect.height > 2, knobRect.width > 2 else { return }
        let dark = isDarkMode
        let targetWidth: CGFloat = (isHovered || isDraggingThumb) ? 9.5 : 8.0
        let dx = max(1.0, (knobRect.width - targetWidth) / 2.0)
        knobRect = knobRect.insetBy(dx: dx, dy: 3.0)
        if knobRect.height < 24 {
            let extra = (24 - knobRect.height) / 2.0
            knobRect = knobRect.insetBy(dx: 0, dy: -extra)
            knobRect.origin.y = max(3.0, min(bounds.height - 3.0 - knobRect.height, knobRect.origin.y))
        }
        let alpha: CGFloat
        if isDraggingThumb {
            alpha = dark ? 0.72 : 0.58
        } else if isHovered {
            alpha = dark ? 0.54 : 0.42
        } else {
            alpha = dark ? 0.34 : 0.25
        }
        let fillColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(alpha)
        let path = NSBezierPath(roundedRect: knobRect, xRadius: knobRect.width / 2, yRadius: knobRect.width / 2)
        fillColor.setFill()
        path.fill()
    }
}

@MainActor
final class NestedMessageScrollView: NSScrollView {
    var onUserScrolled: (() -> Void)?

    var canScrollVertically: Bool {
        guard let doc = documentView else { return false }
        return doc.frame.height > contentView.bounds.height + 1.0
    }

    override func scrollWheel(with event: NSEvent) {
        guard canScrollVertically else {
            nextResponder?.scrollWheel(with: event)
            return
        }

        let dy = event.scrollingDeltaY
        if abs(dy) > 0.01 {
            let maxY = max(0, (documentView?.frame.height ?? 0) - contentView.bounds.height)
            let curY = contentView.bounds.origin.y
            let atTopAndScrollingUp = curY <= 0.5 && dy > 0
            let atBottomAndScrollingDown = curY >= maxY - 0.5 && dy < 0
            if atTopAndScrollingUp || atBottomAndScrollingDown {
                nextResponder?.scrollWheel(with: event)
                return
            }
            onUserScrolled?()
        }
        super.scrollWheel(with: event)
    }
}

@MainActor
final class MessageReplyPanelView: NSView {
    let threadId: String
    private var itemKind: AlertKind
    private let isSingleMode: Bool
    private let maxMessageHeight: CGFloat
    private let contentWidth: CGFloat

    private let stack = NSStackView()

    private let waitingBox = NSView()
    private let waitingIcon = NSImageView()
    private let waitingLabel = NSTextField(wrappingLabelWithString: "")

    private let messageBox = NSView()
    private let messageScroll = NestedMessageScrollView()
    private let messageTextView = FirstMouseTextView()
    private var messageScrollHeightConstraint: NSLayoutConstraint!

    private let composerBox = NSView()
    private let composerScroll = NSScrollView()
    let replyTextView = ReplyTextView()
    private let sendButton = SendIconButton()
    private var composerScrollHeightConstraint: NSLayoutConstraint?

    private let errorLabel = NSTextField(labelWithString: "")

    private var isComposerFocused = false
    private var isSending = false
    private var currentWaitingFor: String?
    private var currentMessageText: String?
    private var isLoadingMessage: Bool = false
    private var hasRenderedMessageOnce = false
    private var needsScrollToBottom = true
    private var userHasManuallyScrolled = false
    private var isProgrammaticScroll = false

    var onDraftChange: ((String, String) -> Void)?
    var onSendReply: ((String, String) -> Void)?
    var onHeightChange: (() -> Void)?
    var onEscapeFromInput: (() -> Void)?

    init(
        item: QueueItem,
        draft: String,
        isLoadingMessage: Bool,
        isSending: Bool,
        errorText: String?,
        isSingleMode: Bool,
        contentWidth: CGFloat
    ) {
        self.threadId = item.id
        self.itemKind = item.kind
        self.isSingleMode = isSingleMode
        self.maxMessageHeight = isSingleMode ? 176 : 136
        self.contentWidth = contentWidth
        self.isSending = isSending
        self.isLoadingMessage = isLoadingMessage
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // 0. Waiting-For Callout Box (shown for approval / input / secret with detail)
        waitingBox.wantsLayer = true
        waitingBox.layer?.cornerRadius = 9
        waitingBox.layer?.cornerCurve = .continuous
        waitingBox.translatesAutoresizingMaskIntoConstraints = false

        waitingIcon.translatesAutoresizingMaskIntoConstraints = false
        waitingBox.addSubview(waitingIcon)

        waitingLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        waitingLabel.textColor = .labelColor
        waitingLabel.isSelectable = true
        waitingLabel.maximumNumberOfLines = 3
        waitingLabel.lineBreakMode = .byTruncatingTail
        waitingLabel.preferredMaxLayoutWidth = max(160, contentWidth - 42)
        waitingLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        waitingLabel.translatesAutoresizingMaskIntoConstraints = false
        waitingBox.addSubview(waitingLabel)

        NSLayoutConstraint.activate([
            waitingIcon.leadingAnchor.constraint(equalTo: waitingBox.leadingAnchor, constant: 10),
            waitingIcon.topAnchor.constraint(equalTo: waitingBox.topAnchor, constant: 9),
            waitingIcon.widthAnchor.constraint(equalToConstant: 14),
            waitingIcon.heightAnchor.constraint(equalToConstant: 14),

            waitingLabel.leadingAnchor.constraint(equalTo: waitingIcon.trailingAnchor, constant: 8),
            waitingLabel.trailingAnchor.constraint(equalTo: waitingBox.trailingAnchor, constant: -10),
            waitingLabel.topAnchor.constraint(equalTo: waitingBox.topAnchor, constant: 7),
            waitingLabel.bottomAnchor.constraint(equalTo: waitingBox.bottomAnchor, constant: -7),
        ])

        stack.addArrangedSubview(waitingBox)
        waitingBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 1. Last Assistant Message Preview Box (strictly assistant messages only)
        messageBox.wantsLayer = true
        messageBox.layer?.cornerRadius = 10
        messageBox.layer?.cornerCurve = .continuous
        messageBox.translatesAutoresizingMaskIntoConstraints = false

        messageScroll.drawsBackground = false
        messageScroll.borderType = .noBorder
        messageScroll.hasVerticalScroller = false
        messageScroll.autohidesScrollers = false
        messageScroll.scrollerStyle = .legacy
        messageScroll.verticalScroller = SmoothThickScroller()
        messageScroll.translatesAutoresizingMaskIntoConstraints = false
        messageScroll.onUserScrolled = { [weak self] in
            self?.userHasManuallyScrolled = true
            self?.needsScrollToBottom = false
        }

        messageScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMessageScrollBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: messageScroll.contentView
        )

        messageTextView.drawsBackground = false
        messageTextView.isEditable = false
        messageTextView.isSelectable = true
        messageTextView.isRichText = true
        messageTextView.importsGraphics = false
        messageTextView.textContainerInset = NSSize(width: 10, height: 8)
        messageTextView.textContainer?.lineFragmentPadding = 0
        messageTextView.textContainer?.widthTracksTextView = true
        messageTextView.isHorizontallyResizable = false
        messageTextView.isVerticallyResizable = true
        messageTextView.autoresizingMask = [.width]
        messageTextView.frame = NSRect(x: 0, y: 0, width: max(180, contentWidth), height: 40)

        messageScroll.documentView = messageTextView
        messageBox.addSubview(messageScroll)

        messageScrollHeightConstraint = messageScroll.heightAnchor.constraint(equalToConstant: 44)
        messageScrollHeightConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            messageScroll.topAnchor.constraint(equalTo: messageBox.topAnchor),
            messageScroll.leadingAnchor.constraint(equalTo: messageBox.leadingAnchor),
            messageScroll.trailingAnchor.constraint(equalTo: messageBox.trailingAnchor),
            messageScroll.bottomAnchor.constraint(equalTo: messageBox.bottomAnchor),
            messageScrollHeightConstraint,
        ])

        stack.addArrangedSubview(messageBox)
        messageBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 2. Inline Reply Composer (only for ready/input threads — never for approval or secret prompts)
        let supportsInlineReply = isValidT3ThreadId(item.id) && (item.kind == .ready || item.kind == .input)
        if supportsInlineReply {
            composerBox.wantsLayer = true
            composerBox.layer?.cornerRadius = 10
            composerBox.layer?.cornerCurve = .continuous
            composerBox.translatesAutoresizingMaskIntoConstraints = false

            composerScroll.drawsBackground = false
            composerScroll.borderType = .noBorder
            composerScroll.hasVerticalScroller = false
            composerScroll.autohidesScrollers = true
            composerScroll.scrollerStyle = .overlay
            composerScroll.translatesAutoresizingMaskIntoConstraints = false

            replyTextView.threadId = item.id
            replyTextView.drawsBackground = false
            replyTextView.isEditable = !isSending
            replyTextView.isSelectable = true
            replyTextView.isRichText = false
            replyTextView.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
            replyTextView.textColor = .labelColor
            replyTextView.insertionPointColor = .labelColor
            replyTextView.textContainerInset = NSSize(width: 0, height: 4)
            replyTextView.textContainer?.lineFragmentPadding = 2
            replyTextView.textContainer?.widthTracksTextView = true
            replyTextView.isHorizontallyResizable = false
            replyTextView.isVerticallyResizable = true
            replyTextView.autoresizingMask = [.width]
            replyTextView.frame = NSRect(x: 0, y: 0, width: max(140, contentWidth - 48), height: 24)
            replyTextView.placeholderText = "Reply to thread…"
            replyTextView.string = draft

            replyTextView.onTextChanged = { [weak self] text in
                guard let self else { return }
                self.onDraftChange?(self.threadId, text)
                self.updateSendButtonState()
                self.recomputeComposerHeight(notifyIfChanged: true)
            }
            replyTextView.onSubmit = { [weak self] in
                self?.triggerSend()
            }
            replyTextView.onEscape = { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(nil)
                self.onEscapeFromInput?()
            }
            replyTextView.onFocusChange = { [weak self] focused in
                self?.isComposerFocused = focused
                self?.updateAppearance()
            }

            composerScroll.documentView = replyTextView

            sendButton.translatesAutoresizingMaskIntoConstraints = false
            sendButton.onClick = { [weak self] in
                self?.triggerSend()
            }

            composerBox.addSubview(composerScroll)
            composerBox.addSubview(sendButton)

            let composerH = composerScroll.heightAnchor.constraint(equalToConstant: 24)
            composerH.priority = NSLayoutConstraint.Priority(751)
            self.composerScrollHeightConstraint = composerH

            NSLayoutConstraint.activate([
                composerScroll.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor, constant: 10),
                composerScroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -6),
                composerScroll.topAnchor.constraint(equalTo: composerBox.topAnchor, constant: 6),
                composerScroll.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor, constant: -6),
                composerH,

                sendButton.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor, constant: -6),
                sendButton.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor, constant: -6),
            ])

            stack.addArrangedSubview(composerBox)
            composerBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // 3. Inline Error Label
        errorLabel.font = NSFont.systemFont(ofSize: 11.2, weight: .medium)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.maximumNumberOfLines = 2
        errorLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(errorLabel)
        errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        updateWaitingFor(item.kind == .ready ? nil : item.waitingFor, kind: item.kind, notifyIfChanged: false)
        updateMessage(item.lastMessage, isLoading: isLoadingMessage && item.lastMessage == nil && item.kind == .ready, notifyIfChanged: false)
        setSending(isSending)
        setError(errorText, notifyIfChanged: false)
        recomputeComposerHeight(notifyIfChanged: false)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
        renderMessageText()
    }

    override func layout() {
        super.layout()
        syncMessageDocumentSizeAndScroll()
    }

    @objc private func handleMessageScrollBoundsChanged(_ note: Notification) {
        guard !isProgrammaticScroll else { return }
        if !needsScrollToBottom {
            userHasManuallyScrolled = true
        }
    }

    func updateWaitingFor(_ text: String?, kind: AlertKind, notifyIfChanged: Bool = true) {
        self.itemKind = kind
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (cleaned?.isEmpty == false) ? cleaned : nil
        let wasHidden = waitingBox.isHidden
        let changed = normalized != currentWaitingFor
        self.currentWaitingFor = normalized

        if let normalized {
            waitingBox.isHidden = false
            waitingLabel.stringValue = normalized
        } else {
            waitingBox.isHidden = true
            waitingLabel.stringValue = ""
        }
        updateAppearance()

        if notifyIfChanged && (wasHidden != waitingBox.isHidden || changed) {
            onHeightChange?()
        }
    }

    func updateMessage(_ text: String?, isLoading: Bool, notifyIfChanged: Bool = true) {
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (cleaned?.isEmpty == false) ? cleaned : nil

        if hasRenderedMessageOnce && normalized == currentMessageText && isLoading == isLoadingMessage {
            return
        }

        let textChanged = (normalized != currentMessageText)
        self.currentMessageText = normalized
        self.isLoadingMessage = isLoading
        self.hasRenderedMessageOnce = true

        renderMessageText()
        let prevHeight = messageScrollHeightConstraint.constant
        let wasHidden = messageBox.isHidden

        if let normalized, !normalized.isEmpty {
            messageBox.isHidden = false
            let (measured, needsScroll) = measureMessageHeight()
            messageScrollHeightConstraint.constant = measured
            messageScroll.hasVerticalScroller = needsScroll
            messageScroll.verticalScrollElasticity = needsScroll ? .automatic : .none
            if textChanged && !userHasManuallyScrolled {
                needsScrollToBottom = true
                syncMessageDocumentSizeAndScroll()
                DispatchQueue.main.async { [weak self] in
                    self?.scrollToBottomIfNeeded()
                }
            }
        } else if isLoading {
            messageBox.isHidden = false
            messageScrollHeightConstraint.constant = 34
            messageScroll.hasVerticalScroller = false
            messageScroll.verticalScrollElasticity = .none
        } else {
            messageBox.isHidden = true
            messageScrollHeightConstraint.constant = 0
            messageScroll.hasVerticalScroller = false
            messageScroll.verticalScrollElasticity = .none
        }

        if notifyIfChanged && (wasHidden != messageBox.isHidden || abs(prevHeight - messageScrollHeightConstraint.constant) > 1.0) {
            onHeightChange?()
        }
    }

    func scrollToBottomIfNeeded() {
        guard needsScrollToBottom, !messageBox.isHidden else { return }
        syncMessageDocumentSizeAndScroll()
    }

    private func syncMessageDocumentSizeAndScroll() {
        guard !messageBox.isHidden else { return }
        let clipSize = messageScroll.contentView.bounds.size
        guard clipSize.width > 20, clipSize.height > 1 else { return }

        let innerWidth = max(100, clipSize.width - messageTextView.textContainerInset.width * 2)
        if let tc = messageTextView.textContainer, let lm = messageTextView.layoutManager {
            tc.containerSize = NSSize(width: innerWidth, height: .greatestFiniteMagnitude)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            let docH = max(clipSize.height, ceil(used.height + messageTextView.textContainerInset.height * 2 + 2))
            if abs(messageTextView.frame.width - clipSize.width) > 0.5 || abs(messageTextView.frame.height - docH) > 0.5 {
                messageTextView.frame = NSRect(x: 0, y: 0, width: clipSize.width, height: docH)
            }

            if needsScrollToBottom {
                let maxY = max(0, docH - clipSize.height)
                isProgrammaticScroll = true
                messageScroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
                messageScroll.reflectScrolledClipView(messageScroll.contentView)
                isProgrammaticScroll = false

                // Clear the pending auto-scroll once the clip view has reached its target height
                if clipSize.height >= messageScrollHeightConstraint.constant - 2.0 {
                    needsScrollToBottom = false
                }
            }
        }
    }

    func setSending(_ sending: Bool) {
        self.isSending = sending
        replyTextView.isEditable = !sending
        sendButton.isSending = sending
        updateSendButtonState()
    }

    func setError(_ text: String?, notifyIfChanged: Bool = true) {
        let wasHidden = errorLabel.isHidden
        if let text, !text.isEmpty {
            errorLabel.stringValue = text
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }
        if notifyIfChanged && wasHidden != errorLabel.isHidden {
            onHeightChange?()
        }
    }

    private func updateSendButtonState() {
        let trimmed = replyTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        sendButton.isEnabled = !trimmed.isEmpty && !isSending
    }

    private func triggerSend() {
        guard !isSending else { return }
        let trimmed = replyTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        setError(nil)
        setSending(true)
        onSendReply?(threadId, trimmed)
    }

    private func renderMessageText() {
        let dark = isDarkMode
        if let text = currentMessageText, !text.isEmpty {
            let attr = formatMessageAttributedString(text, isDark: dark)
            messageTextView.textStorage?.setAttributedString(attr)
        } else if isLoadingMessage {
            let attr = NSAttributedString(
                string: "Loading last message…",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]
            )
            messageTextView.textStorage?.setAttributedString(attr)
        } else {
            messageTextView.string = ""
        }
    }

    private func measureRawHeight(forWidth width: CGFloat) -> CGFloat {
        let innerWidth = max(100, width - messageTextView.textContainerInset.width * 2)
        messageTextView.frame.size.width = width
        if let tc = messageTextView.textContainer, let lm = messageTextView.layoutManager {
            tc.containerSize = NSSize(width: innerWidth, height: .greatestFiniteMagnitude)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            return ceil(used.height + messageTextView.textContainerInset.height * 2 + 2)
        }
        return 60
    }

    private func measureMessageHeight() -> (visibleHeight: CGFloat, needsScroll: Bool) {
        let fullWidth = max(180, contentWidth)
        let rawNoScroller = measureRawHeight(forWidth: fullWidth)
        if rawNoScroller <= maxMessageHeight {
            return (max(36, rawNoScroller), false)
        }
        // Account for the 14pt legacy SmoothThickScroller column so wrapping matches visible layout
        let rawWithScroller = measureRawHeight(forWidth: max(160, fullWidth - 14))
        return (min(maxMessageHeight, max(36, rawWithScroller)), rawWithScroller > maxMessageHeight + 1)
    }

    private func recomputeComposerHeight(notifyIfChanged: Bool) {
        guard let composerScrollHeightConstraint else { return }
        let scrollWidth = max(140, contentWidth - 48)
        replyTextView.frame.size.width = scrollWidth
        let minH: CGFloat = 24
        let maxH: CGFloat = 62
        var targetH = minH
        if let tc = replyTextView.textContainer, let lm = replyTextView.layoutManager {
            tc.containerSize = NSSize(width: scrollWidth - 4, height: .greatestFiniteMagnitude)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            let total = ceil(used.height + replyTextView.textContainerInset.height * 2)
            targetH = min(maxH, max(minH, total))
        }
        composerScroll.hasVerticalScroller = targetH >= maxH - 1
        let prev = composerScrollHeightConstraint.constant
        if abs(prev - targetH) > 1.0 {
            composerScrollHeightConstraint.constant = targetH
            if notifyIfChanged {
                onHeightChange?()
            }
        }
    }

    private func updateAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let waitSymbol: String
            switch itemKind {
            case .approval: waitSymbol = "exclamationmark.shield.fill"
            case .secret: waitSymbol = "key.fill"
            case .input: waitSymbol = "questionmark.circle.fill"
            case .ready: waitSymbol = "info.circle.fill"
            }
            if let img = NSImage(systemSymbolName: waitSymbol, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
                waitingIcon.image = img.withSymbolConfiguration(cfg)
            }
            waitingIcon.contentTintColor = .systemOrange
            waitingBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(dark ? 0.14 : 0.10).cgColor
            waitingBox.layer?.borderWidth = 0.5
            waitingBox.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(dark ? 0.34 : 0.28).cgColor

            messageBox.layer?.backgroundColor = (dark
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.black.withAlphaComponent(0.035)).cgColor
            messageBox.layer?.borderWidth = 0.5
            messageBox.layer?.borderColor = (dark
                ? NSColor.white.withAlphaComponent(0.09)
                : NSColor.black.withAlphaComponent(0.07)).cgColor

            composerBox.layer?.backgroundColor = (dark
                ? NSColor.black.withAlphaComponent(0.24)
                : NSColor.white.withAlphaComponent(0.65)).cgColor
            composerBox.layer?.borderWidth = isComposerFocused ? 1.0 : 0.5
            composerBox.layer?.borderColor = isComposerFocused
                ? NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
                : (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.12)).cgColor
        }
    }
}

// MARK: - Single-Session Collapsible Header Card

@MainActor
final class SingleHeaderCardView: NSView {
    private(set) var item: QueueItem
    private let isExpanded: Bool

    private let togglePill = NSView()
    private let toggleLabel = NSTextField(labelWithString: "")
    private let toggleChevron = NSImageView()

    let titleLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    private let waitingRow = NSView()
    private let waitingIcon = NSImageView()
    private let waitingText = NSTextField(labelWithString: "")

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var onToggleExpand: ((String) -> Void)?

    init(
        item: QueueItem,
        isReminder: Bool,
        isExpanded: Bool,
        iconBlock: NSView,
        reminderPill: NSView?,
        detailText: String
    ) {
        self.item = item
        self.isExpanded = isExpanded
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous

        let headingLabel = NSTextField(labelWithString: item.kind.heading)
        headingLabel.font = NSFont.systemFont(ofSize: 14.5, weight: .semibold)
        headingLabel.textColor = .labelColor
        headingLabel.lineBreakMode = .byTruncatingTail
        headingLabel.maximumNumberOfLines = 1
        headingLabel.setContentHuggingPriority(.required, for: .vertical)

        var leftHeadingViews: [NSView] = [headingLabel]
        if let reminderPill {
            leftHeadingViews.append(reminderPill)
        }
        let leftHeadingStack = NSStackView(views: leftHeadingViews)
        leftHeadingStack.orientation = .horizontal
        leftHeadingStack.alignment = .centerY
        leftHeadingStack.spacing = 7
        leftHeadingStack.translatesAutoresizingMaskIntoConstraints = false

        // Right-aligned disclosure pill ("Message ⌄" / "Reply ⌄" / "Details ⌄" / "Hide ⌃")
        togglePill.wantsLayer = true
        togglePill.layer?.cornerRadius = 6.5
        togglePill.layer?.cornerCurve = .continuous
        togglePill.translatesAutoresizingMaskIntoConstraints = false

        let chevName = isExpanded ? "chevron.up" : "chevron.down"
        if let img = NSImage(systemSymbolName: chevName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            toggleChevron.image = img.withSymbolConfiguration(cfg)
        }
        toggleChevron.translatesAutoresizingMaskIntoConstraints = false

        toggleLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        toggleLabel.lineBreakMode = .byClipping
        toggleLabel.setContentHuggingPriority(.required, for: .horizontal)
        toggleLabel.translatesAutoresizingMaskIntoConstraints = false

        togglePill.addSubview(toggleLabel)
        togglePill.addSubview(toggleChevron)

        NSLayoutConstraint.activate([
            toggleLabel.leadingAnchor.constraint(equalTo: togglePill.leadingAnchor, constant: 7),
            toggleLabel.topAnchor.constraint(equalTo: togglePill.topAnchor, constant: 2.5),
            toggleLabel.bottomAnchor.constraint(equalTo: togglePill.bottomAnchor, constant: -2.5),
            toggleChevron.leadingAnchor.constraint(equalTo: toggleLabel.trailingAnchor, constant: 4),
            toggleChevron.trailingAnchor.constraint(equalTo: togglePill.trailingAnchor, constant: -6.5),
            toggleChevron.centerYAnchor.constraint(equalTo: togglePill.centerYAnchor),
        ])

        let headingBar = NSView()
        headingBar.translatesAutoresizingMaskIntoConstraints = false
        headingBar.addSubview(leftHeadingStack)
        headingBar.addSubview(togglePill)

        NSLayoutConstraint.activate([
            leftHeadingStack.leadingAnchor.constraint(equalTo: headingBar.leadingAnchor),
            leftHeadingStack.topAnchor.constraint(equalTo: headingBar.topAnchor),
            leftHeadingStack.bottomAnchor.constraint(equalTo: headingBar.bottomAnchor),
            leftHeadingStack.trailingAnchor.constraint(lessThanOrEqualTo: togglePill.leadingAnchor, constant: -8),

            togglePill.trailingAnchor.constraint(equalTo: headingBar.trailingAnchor),
            togglePill.centerYAnchor.constraint(equalTo: leftHeadingStack.centerYAnchor),
        ])

        titleLabel.stringValue = item.title
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        detailLabel.stringValue = detailText
        detailLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentHuggingPriority(.required, for: .vertical)
        detailLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        // Compact single-line waiting-for preview (shown while collapsed so user sees what it's waiting on)
        waitingRow.wantsLayer = true
        waitingRow.layer?.cornerRadius = 6
        waitingRow.layer?.cornerCurve = .continuous
        waitingRow.translatesAutoresizingMaskIntoConstraints = false

        waitingIcon.translatesAutoresizingMaskIntoConstraints = false
        waitingRow.addSubview(waitingIcon)

        waitingText.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        waitingText.textColor = .labelColor
        waitingText.lineBreakMode = .byTruncatingTail
        waitingText.maximumNumberOfLines = 1
        waitingText.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        waitingText.translatesAutoresizingMaskIntoConstraints = false
        waitingRow.addSubview(waitingText)

        NSLayoutConstraint.activate([
            waitingIcon.leadingAnchor.constraint(equalTo: waitingRow.leadingAnchor, constant: 6),
            waitingIcon.centerYAnchor.constraint(equalTo: waitingRow.centerYAnchor),
            waitingIcon.widthAnchor.constraint(equalToConstant: 12),
            waitingIcon.heightAnchor.constraint(equalToConstant: 12),

            waitingText.leadingAnchor.constraint(equalTo: waitingIcon.trailingAnchor, constant: 5),
            waitingText.trailingAnchor.constraint(equalTo: waitingRow.trailingAnchor, constant: -7),
            waitingText.topAnchor.constraint(equalTo: waitingRow.topAnchor, constant: 3),
            waitingText.bottomAnchor.constraint(equalTo: waitingRow.bottomAnchor, constant: -3),
        ])

        let textStack = NSStackView(views: [headingBar, titleLabel, detailLabel, waitingRow])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.setCustomSpacing(5, after: detailLabel)
        textStack.setHuggingPriority(.required, for: .vertical)
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconBlock)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            headingBar.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            waitingRow.widthAnchor.constraint(lessThanOrEqualTo: textStack.widthAnchor),

            iconBlock.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconBlock.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            iconBlock.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4),

            textStack.leadingAnchor.constraint(equalTo: iconBlock.trailingAnchor, constant: 13),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])

        refreshWaitingLine()
        refreshExpandability()
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var isExpandable: Bool {
        if isExpanded { return true }
        let hasMessage = !(item.lastMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasTruncatedWaiting = (item.waitingFor?.count ?? 0) > 56
        switch item.kind {
        case .ready, .input:
            return isValidT3ThreadId(item.id) || hasMessage || hasTruncatedWaiting
        case .approval, .secret:
            return hasMessage || hasTruncatedWaiting
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01, isExpandable else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    func updateInPlace(item: QueueItem, detailText: String) {
        self.item = item
        titleLabel.stringValue = item.title
        detailLabel.stringValue = detailText
        refreshWaitingLine()
        refreshExpandability()
        updateAppearance()
    }

    private func refreshExpandability() {
        let expandable = isExpandable
        togglePill.isHidden = !expandable
        if expandable {
            let collapsedTitle: String
            switch item.kind {
            case .ready: collapsedTitle = "Message"
            case .input: collapsedTitle = "Reply"
            case .approval, .secret: collapsedTitle = "Details"
            }
            toggleLabel.stringValue = isExpanded ? "Hide" : collapsedTitle
            if item.kind == .approval || item.kind == .secret {
                toolTip = isExpanded ? "Hide details" : "Click to show full details"
            } else {
                toolTip = isExpanded ? "Hide message & reply" : "Click to show last message & reply"
            }
        } else {
            toolTip = nil
            isHovered = false
            isPressed = false
        }
    }

    private func refreshWaitingLine() {
        let shouldShow = !isExpanded && item.kind != .ready && !(item.waitingFor ?? "").isEmpty
        if shouldShow, let detail = item.waitingFor {
            waitingRow.isHidden = false
            waitingText.stringValue = detail
        } else {
            waitingRow.isHidden = true
            waitingText.stringValue = ""
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isExpandable else { return }
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isExpandable else { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isExpandable else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        if wasPressed && inside {
            onToggleExpand?(item.id)
        }
    }

    private func updateAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPressed {
                layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.06)).cgColor
            } else if isHovered {
                layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.055) : NSColor.black.withAlphaComponent(0.035)).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }

            let pillBg: NSColor
            if isHovered || isExpanded {
                pillBg = dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)
            } else {
                pillBg = dark ? NSColor.white.withAlphaComponent(0.075) : NSColor.black.withAlphaComponent(0.05)
            }
            togglePill.layer?.backgroundColor = pillBg.cgColor
            togglePill.layer?.borderWidth = 0.5
            togglePill.layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.09)).cgColor
            toggleLabel.textColor = (isHovered || isExpanded) ? .labelColor : .secondaryLabelColor
            toggleChevron.contentTintColor = (isHovered || isExpanded) ? .labelColor : .secondaryLabelColor

            let waitSymbol: String
            switch item.kind {
            case .approval: waitSymbol = "exclamationmark.shield.fill"
            case .secret: waitSymbol = "key.fill"
            case .input: waitSymbol = "questionmark.circle.fill"
            case .ready: waitSymbol = "info.circle.fill"
            }
            if let img = NSImage(systemSymbolName: waitSymbol, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
                waitingIcon.image = img.withSymbolConfiguration(cfg)
            }
            waitingIcon.contentTintColor = .systemOrange
            waitingRow.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(dark ? 0.14 : 0.10).cgColor
            waitingRow.layer?.borderWidth = 0.5
            waitingRow.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(dark ? 0.30 : 0.24).cgColor
        }
    }
}

// MARK: - Thread List Row (Multi-Session Mode with Inline Expand/Reply)

@MainActor
final class SmallCloseButton: NSView {
    private let iconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        if let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss thread") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(cfg)
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        if wasPressed && inside { onClick?() }
    }

    private func updateAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPressed {
                layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.12)).cgColor
                iconView.contentTintColor = .labelColor
            } else if isHovered {
                layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.07)).cgColor
                iconView.contentTintColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                iconView.contentTintColor = .tertiaryLabelColor
            }
        }
    }
}

@MainActor
final class ThreadRowView: NSView {
    private(set) var item: QueueItem
    private let isExpanded: Bool

    private let headerArea = NSView()
    private let statusDot = NSView()
    private let statusGlyph = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let closeButton = SmallCloseButton()
    private(set) var detailPanel: MessageReplyPanelView?

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var onToggleExpand: ((String) -> Void)?
    var onDismiss: ((String) -> Void)?

    init(
        item: QueueItem,
        isExpanded: Bool,
        draft: String,
        isLoadingMessage: Bool,
        isSending: Bool,
        errorText: String?,
        rowWidth: CGFloat,
        onDraftChange: @escaping (String, String) -> Void,
        onSendReply: @escaping (String, String) -> Void,
        onHeightChange: @escaping () -> Void,
        onEscapeFromInput: @escaping () -> Void
    ) {
        self.item = item
        self.isExpanded = isExpanded
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        headerArea.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerArea)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 11
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        headerArea.addSubview(statusDot)

        statusGlyph.translatesAutoresizingMaskIntoConstraints = false
        statusDot.addSubview(statusGlyph)

        titleLabel.stringValue = item.title
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.maximumNumberOfLines = 1
        metaLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, metaLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        headerArea.addSubview(textStack)

        let chevSymbol = isExpanded ? "chevron.down" : "chevron.right"
        if let img = NSImage(systemSymbolName: chevSymbol, accessibilityDescription: isExpanded ? "Collapse" : "Expand") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            chevronView.image = img.withSymbolConfiguration(cfg)
        }
        chevronView.contentTintColor = .tertiaryLabelColor
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        headerArea.addSubview(chevronView)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.onClick = { [weak self] in
            guard let self else { return }
            self.onDismiss?(self.item.id)
        }
        headerArea.addSubview(closeButton)

        var constraints: [NSLayoutConstraint] = [
            headerArea.topAnchor.constraint(equalTo: topAnchor),
            headerArea.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerArea.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerArea.heightAnchor.constraint(equalToConstant: 52),

            statusDot.leadingAnchor.constraint(equalTo: headerArea.leadingAnchor, constant: 10),
            statusDot.centerYAnchor.constraint(equalTo: headerArea.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 22),
            statusDot.heightAnchor.constraint(equalToConstant: 22),

            statusGlyph.centerXAnchor.constraint(equalTo: statusDot.centerXAnchor),
            statusGlyph.centerYAnchor.constraint(equalTo: statusDot.centerYAnchor),
            statusGlyph.widthAnchor.constraint(equalToConstant: 11),
            statusGlyph.heightAnchor.constraint(equalToConstant: 11),

            textStack.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -8),
            textStack.centerYAnchor.constraint(equalTo: headerArea.centerYAnchor),

            chevronView.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            chevronView.centerYAnchor.constraint(equalTo: headerArea.centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 12),

            closeButton.trailingAnchor.constraint(equalTo: headerArea.trailingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: headerArea.centerYAnchor),
        ]

        if isExpanded {
            let panel = MessageReplyPanelView(
                item: item,
                draft: draft,
                isLoadingMessage: isLoadingMessage,
                isSending: isSending,
                errorText: errorText,
                isSingleMode: false,
                contentWidth: max(200, rowWidth - 20)
            )
            panel.onDraftChange = onDraftChange
            panel.onSendReply = onSendReply
            panel.onHeightChange = onHeightChange
            panel.onEscapeFromInput = onEscapeFromInput
            addSubview(panel)
            self.detailPanel = panel

            constraints.append(contentsOf: [
                panel.topAnchor.constraint(equalTo: headerArea.bottomAnchor, constant: 2),
                panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                panel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            ])
        } else {
            constraints.append(headerArea.bottomAnchor.constraint(equalTo: bottomAnchor))
        }

        NSLayoutConstraint.activate(constraints)

        refreshMeta()
        refreshExpandability()
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var isExpandable: Bool {
        if isExpanded { return true }
        let hasMessage = !(item.lastMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasTruncatedWaiting = (item.waitingFor?.count ?? 0) > 44
        switch item.kind {
        case .ready, .input:
            return isValidT3ThreadId(item.id) || hasMessage || hasTruncatedWaiting
        case .approval, .secret:
            return hasMessage || hasTruncatedWaiting
        }
    }

    private func refreshExpandability() {
        chevronView.isHidden = !isExpandable
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let panel = detailPanel, !panel.isHidden {
            let panelPt = panel.convert(local, from: self)
            if panel.bounds.contains(panelPt) {
                return panel.hitTest(local)
            }
        }
        let headerPt = headerArea.convert(local, from: self)
        if headerArea.bounds.contains(headerPt) {
            if let closeHit = closeButton.hitTest(headerPt) {
                return closeHit
            }
            return isExpandable ? self : nil
        }
        return isExpandable ? self : nil
    }

    func updateInPlace(item: QueueItem, isLoadingMessage: Bool) {
        self.item = item
        titleLabel.stringValue = item.title
        refreshMeta()
        refreshExpandability()
        detailPanel?.updateWaitingFor(item.kind == .ready ? nil : item.waitingFor, kind: item.kind)
        detailPanel?.updateMessage(item.lastMessage, isLoading: isLoadingMessage && item.lastMessage == nil && item.kind == .ready)
    }

    func refreshMeta() {
        let attr = NSMutableAttributedString()
        let statusColor: NSColor = (item.kind == .ready) ? .secondaryLabelColor : .systemOrange
        attr.append(NSAttributedString(
            string: item.kind.shortStatus,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: item.kind == .ready ? .regular : .medium),
                .foregroundColor: statusColor,
            ]
        ))

        var tailParts: [String] = []
        if item.isReminded == true {
            tailParts.append("Reminder")
        }
        if item.kind != .ready, let wf = item.waitingFor, !wf.isEmpty,
           let shortWf = Store.sanitizeSingleLine(wf, maxLength: 44) {
            tailParts.append(shortWf)
        }
        if let provider = item.provider, !provider.isEmpty {
            tailParts.append(provider)
        }
        if let project = item.project, !project.isEmpty, project != item.title {
            tailParts.append(project)
        }
        tailParts.append(relativeTimeString(from: item.updatedAt))

        if !tailParts.isEmpty {
            attr.append(NSAttributedString(
                string: " · " + tailParts.joined(separator: " · "),
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            ))
        }
        metaLabel.attributedStringValue = attr
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: headerArea.frame,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        updateTrackingAreas()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isExpandable else { return }
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isExpandable else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard headerArea.frame.contains(pt) else { return }
        let closePt = headerArea.convert(pt, from: self)
        if closeButton.frame.contains(closePt) { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isExpandable else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let wasPressed = isPressed
        isPressed = false
        updateAppearance()
        let closePt = headerArea.convert(pt, from: self)
        if wasPressed && headerArea.frame.contains(pt) && !closeButton.frame.contains(closePt) {
            onToggleExpand?(item.id)
        }
    }

    private func updateAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let symbolName: String
            let dotBg: NSColor
            switch item.kind {
            case .ready:
                symbolName = "checkmark"
                dotBg = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.24 : 0.14)
                statusGlyph.contentTintColor = .controlAccentColor
            case .approval:
                symbolName = "exclamationmark.shield.fill"
                dotBg = NSColor.systemOrange.withAlphaComponent(dark ? 0.24 : 0.16)
                statusGlyph.contentTintColor = .systemOrange
            case .input:
                symbolName = "questionmark"
                dotBg = NSColor.systemOrange.withAlphaComponent(dark ? 0.24 : 0.16)
                statusGlyph.contentTintColor = .systemOrange
            case .secret:
                symbolName = "key.fill"
                dotBg = NSColor.systemOrange.withAlphaComponent(dark ? 0.24 : 0.16)
                statusGlyph.contentTintColor = .systemOrange
            }

            statusDot.layer?.backgroundColor = dotBg.cgColor
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
                statusGlyph.image = img.withSymbolConfiguration(cfg)
            }

            chevronView.contentTintColor = (isHovered || isExpanded) ? .secondaryLabelColor : .tertiaryLabelColor

            let bg: NSColor
            if isPressed {
                bg = dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)
            } else if isExpanded {
                bg = dark ? NSColor.white.withAlphaComponent(0.075) : NSColor.black.withAlphaComponent(0.045)
            } else if isHovered {
                bg = dark ? NSColor.white.withAlphaComponent(0.085) : NSColor.black.withAlphaComponent(0.05)
            } else {
                bg = dark ? NSColor.white.withAlphaComponent(0.045) : NSColor.black.withAlphaComponent(0.03)
            }
            layer?.backgroundColor = bg.cgColor
            layer?.borderWidth = 0.5
            layer?.borderColor = (dark
                ? NSColor.white.withAlphaComponent((isHovered || isExpanded) ? 0.15 : 0.08)
                : NSColor.black.withAlphaComponent((isHovered || isExpanded) ? 0.11 : 0.06)).cgColor
        }
    }
}

// Flipped clip helper for top-aligned NSScrollView content
final class FlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
}

// ScrollView that keeps its flipped documentView width and height synced cleanly
// against its contained NSStackView without conflicting bottom constraints.
@MainActor
final class ThreadListScrollView: NSScrollView {
    weak var managedStack: NSStackView?

    override func layout() {
        super.layout()
        guard let doc = documentView else { return }
        let targetWidth = contentView.bounds.width
        guard targetWidth > 0 else { return }
        if abs(doc.frame.width - targetWidth) > 0.5 {
            var f = doc.frame
            f.size.width = targetWidth
            doc.frame = f
        }
        if let stack = managedStack {
            stack.layoutSubtreeIfNeeded()
            let fitH = max(52, ceil(stack.fittingSize.height))
            if abs(doc.frame.height - fitH) > 0.5 {
                doc.frame = NSRect(x: 0, y: 0, width: targetWidth, height: fitH)
            }
        }
    }
}

// MARK: - Floating Panel

@MainActor
final class FloatingDialogPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        if firstResponder is NSText {
            makeFirstResponder(nil)
            return
        }
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if firstResponder is NSText {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            onReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Dialog Card View (Adapts Seamlessly Between 1 Thread and 2+ Threads)

@MainActor
final class DialogCardView: NSView {
    private let effectView = NSVisualEffectView()
    private let borderView = PassThroughView()
    private let bodyContainer = NSView()
    private let separator = NSView()

    let dismissButton: PillButton
    let settingsButton: SettingsButton
    let soundButton: SoundToggleButton
    let remindButton: SplitRemindButton
    let showAppButton: PillButton

    private var rowViews: [ThreadRowView] = []
    private var multiScrollView: ThreadListScrollView?
    private var multiScrollHeightConstraint: NSLayoutConstraint?
    private var multiRowsStack: NSStackView?

    private var singleHeaderCard: SingleHeaderCardView?
    private var singleItem: QueueItem?
    private var singleDetailPanel: MessageReplyPanelView?

    private var currentItems: [QueueItem] = []
    private var isReminder: Bool = false
    private var expandedThreadId: String? = nil
    private var savedMultiScrollY: CGFloat = 0

    var draftsByThreadId: [String: String] = [:]
    var loadedMessageIds = Set<String>()
    var sendingThreadIds = Set<String>()
    var errorByThreadId: [String: String] = [:]

    var onDismissItem: ((String) -> Void)?
    var onOpenApp: (() -> Void)?
    var onToggleExpand: ((String) -> Void)?
    var onDraftChange: ((String, String) -> Void)?
    var onSendReply: ((String, String) -> Void)?
    var onRequestResize: (() -> Void)?
    var onEscapeFromInput: (() -> Void)?

    private static let t3Icon: NSImage = {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kT3BundleId) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 44, height: 44)
            return icon
        }
        return NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil) ?? NSImage()
    }()

    init(prefs: Preferences) {
        self.dismissButton = PillButton(title: "Dismiss", style: .ghost)
        self.settingsButton = SettingsButton(
            isIdleNotifyEnabled: prefs.notifyWhenIdle,
            selectedIdleMinutes: prefs.idleMinutes,
            isSoundEnabled: prefs.soundEnabled,
            selectedSoundName: prefs.soundName
        )
        self.soundButton = SoundToggleButton(
            isSoundEnabled: prefs.soundEnabled,
            selectedSoundName: prefs.soundName
        )
        self.remindButton = SplitRemindButton(selectedMinutes: prefs.remindMinutes)
        self.showAppButton = PillButton(title: "Show \(kT3AppName)", style: .primary)
        super.init(frame: .zero)

        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 18
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        borderView.wantsLayer = true
        borderView.layer?.cornerRadius = 18
        borderView.layer?.cornerCurve = .continuous
        borderView.layer?.borderWidth = 1
        borderView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(borderView)

        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        separator.translatesAutoresizingMaskIntoConstraints = false

        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        soundButton.translatesAutoresizingMaskIntoConstraints = false
        remindButton.translatesAutoresizingMaskIntoConstraints = false
        showAppButton.translatesAutoresizingMaskIntoConstraints = false

        let actionBar = NSView()
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        actionBar.addSubview(dismissButton)
        actionBar.addSubview(settingsButton)
        actionBar.addSubview(soundButton)
        actionBar.addSubview(remindButton)
        actionBar.addSubview(showAppButton)

        effectView.addSubview(bodyContainer)
        effectView.addSubview(separator)
        effectView.addSubview(actionBar)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            borderView.leadingAnchor.constraint(equalTo: leadingAnchor),
            borderView.trailingAnchor.constraint(equalTo: trailingAnchor),
            borderView.topAnchor.constraint(equalTo: topAnchor),
            borderView.bottomAnchor.constraint(equalTo: bottomAnchor),

            bodyContainer.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 16),
            bodyContainer.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 16),
            bodyContainer.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -16),

            separator.topAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 16),
            separator.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -16),
            separator.heightAnchor.constraint(equalToConstant: 1),

            actionBar.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 12),
            actionBar.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 16),
            actionBar.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -16),
            actionBar.bottomAnchor.constraint(equalTo: effectView.bottomAnchor, constant: -14),
            actionBar.heightAnchor.constraint(equalToConstant: 32),

            dismissButton.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor),
            dismissButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            showAppButton.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor),
            showAppButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            remindButton.trailingAnchor.constraint(equalTo: showAppButton.leadingAnchor, constant: -8),
            remindButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            soundButton.trailingAnchor.constraint(equalTo: remindButton.leadingAnchor, constant: -8),
            soundButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            settingsButton.trailingAnchor.constraint(equalTo: soundButton.leadingAnchor, constant: -8),
            settingsButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            settingsButton.leadingAnchor.constraint(greaterThanOrEqualTo: dismissButton.trailingAnchor, constant: 10),
        ])

        updateChromeAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeAppearance()
    }

    func refreshTimestamps() {
        for row in rowViews {
            row.refreshMeta()
        }
        if let item = singleItem, let header = singleHeaderCard {
            header.updateInPlace(item: item, detailText: singleDetailText(for: item))
        }
    }

    func activeReplyView(for threadId: String) -> MessageReplyPanelView? {
        if let single = singleDetailPanel, single.threadId == threadId {
            return single
        }
        return rowViews.first(where: { $0.item.id == threadId })?.detailPanel
    }

    func finalizePostLayoutScroll() {
        if let single = singleDetailPanel {
            single.scrollToBottomIfNeeded()
        }
        for row in rowViews {
            row.detailPanel?.scrollToBottomIfNeeded()
        }
        ensureExpandedRowVisible()
    }

    /// Updates titles, metadata, waiting-for, and last messages in-place without destroying focused ReplyTextView.
    /// Returns true if an in-place update succeeded; false if a full rebuild is needed.
    func updateInPlaceIfSameStructure(items: [QueueItem], isReminder: Bool, expandedThreadId: String?) -> Bool {
        guard self.isReminder == isReminder,
              self.expandedThreadId == expandedThreadId,
              items.map(\.id) == currentItems.map(\.id),
              items.map(\.kind) == currentItems.map(\.kind) else {
            return false
        }

        self.currentItems = items

        if items.count == 1, let item = items.first {
            self.singleItem = item
            singleHeaderCard?.updateInPlace(item: item, detailText: singleDetailText(for: item))
            let isLoading = isValidT3ThreadId(item.id) && !loadedMessageIds.contains(item.id)
            singleDetailPanel?.updateWaitingFor(item.kind == .ready ? nil : item.waitingFor, kind: item.kind)
            singleDetailPanel?.updateMessage(item.lastMessage, isLoading: isLoading && item.lastMessage == nil && item.kind == .ready)
            return true
        }

        if items.count > 1 && rowViews.count == items.count {
            for (idx, item) in items.enumerated() {
                let isLoading = isValidT3ThreadId(item.id) && !loadedMessageIds.contains(item.id)
                rowViews[idx].updateInPlace(item: item, isLoadingMessage: isLoading)
            }
            refreshMultiScrollHeight()
            return true
        }

        return false
    }

    func render(items: [QueueItem], isReminder: Bool, expandedThreadId: String?) {
        if let prevScroll = multiScrollView {
            self.savedMultiScrollY = prevScroll.contentView.bounds.origin.y
        } else if items.count <= 1 {
            self.savedMultiScrollY = 0
        }

        self.currentItems = items
        self.isReminder = isReminder
        self.expandedThreadId = expandedThreadId
        self.rowViews = []
        self.multiScrollView = nil
        self.multiScrollHeightConstraint = nil
        self.multiRowsStack = nil
        self.singleHeaderCard = nil
        self.singleItem = nil
        self.singleDetailPanel = nil

        for sub in bodyContainer.subviews { sub.removeFromSuperview() }

        if items.count <= 1, let item = items.first {
            dismissButton.title = "Dismiss"
            renderSingleItem(item, isReminder: isReminder, isExpanded: expandedThreadId == item.id)
        } else {
            dismissButton.title = "Dismiss All"
            renderMultipleItems(items, isReminder: isReminder, expandedThreadId: expandedThreadId)
        }
        updateChromeAppearance()
    }

    private func maxMultiScrollVisibleHeight() -> CGFloat {
        let screenH = window?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 900
        return min(392, max(200, floor(screenH - 220)))
    }

    func refreshMultiScrollHeight() {
        guard let scrollView = multiScrollView,
              let doc = scrollView.documentView,
              let stack = multiRowsStack,
              let heightConstraint = multiScrollHeightConstraint else {
            return
        }
        let maxVisibleH = maxMultiScrollVisibleHeight()
        let defaultMultiWidth = kMultiPanelWidth - 32
        let fullWidth = max(defaultMultiWidth, bodyContainer.bounds.width > 10 ? bodyContainer.bounds.width : defaultMultiWidth)

        // First measure at fullWidth to determine whether vertical scrolling is needed
        doc.frame = NSRect(x: 0, y: 0, width: fullWidth, height: max(doc.frame.height, 120))
        stack.layoutSubtreeIfNeeded()
        var contentH = max(52, ceil(stack.fittingSize.height))
        let needsScroll = contentH > maxVisibleH + 1

        // When the 14pt legacy SmoothThickScroller is shown, measure at the narrower clip width
        let effectiveWidth = needsScroll ? max(240, fullWidth - 14) : fullWidth
        if abs(doc.frame.width - effectiveWidth) > 0.5 {
            doc.frame = NSRect(x: 0, y: 0, width: effectiveWidth, height: contentH)
            stack.layoutSubtreeIfNeeded()
            contentH = max(52, ceil(stack.fittingSize.height))
        }

        doc.frame = NSRect(x: 0, y: 0, width: effectiveWidth, height: contentH)
        let visibleH = min(contentH, maxVisibleH)
        heightConstraint.constant = visibleH
        scrollView.hasVerticalScroller = needsScroll
        scrollView.verticalScrollElasticity = needsScroll ? .automatic : .none
    }

    func ensureExpandedRowVisible() {
        guard let scrollView = multiScrollView,
              let doc = scrollView.documentView else { return }
        let visibleH = scrollView.contentView.bounds.height
        let contentH = doc.frame.height
        guard visibleH > 1 else { return }
        let maxScrollY = max(0, contentH - visibleH)

        if let expId = expandedThreadId,
           let expandedRow = rowViews.first(where: { $0.item.id == expId }) {
            multiRowsStack?.layoutSubtreeIfNeeded()
            let rowFrame = expandedRow.convert(expandedRow.bounds, to: doc)
            var scrollY = min(maxScrollY, max(0, scrollView.contentView.bounds.origin.y))
            if rowFrame.maxY > scrollY + visibleH {
                scrollY = min(maxScrollY, rowFrame.maxY - visibleH + 6)
            }
            if rowFrame.minY < scrollY {
                scrollY = max(0, rowFrame.minY - 4)
            }
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            savedMultiScrollY = scrollY
        } else {
            let clamped = min(maxScrollY, max(0, scrollView.contentView.bounds.origin.y))
            if abs(clamped - scrollView.contentView.bounds.origin.y) > 0.5 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            savedMultiScrollY = clamped
        }
    }

    private func singleDetailText(for item: QueueItem) -> String {
        var parts = [item.kind.detailVerb]
        if let provider = item.provider, !provider.isEmpty {
            parts.append(provider)
        }
        if let project = item.project, !project.isEmpty, project != item.title {
            parts.append(project)
        }
        parts.append(relativeTimeString(from: item.updatedAt))
        return parts.joined(separator: " · ")
    }

    private func makePill(text: String, accentIndigo: Bool) -> NSView {
        let dark = isDarkMode
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 5.5
        container.layer?.cornerCurve = .continuous
        container.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if accentIndigo {
                label.textColor = dark ? NSColor.systemIndigo.blended(withFraction: 0.35, of: .white) : .systemIndigo
                container.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(dark ? 0.24 : 0.13).cgColor
            } else {
                label.textColor = .secondaryLabelColor
                container.layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.06)).cgColor
            }
        }

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        return container
    }

    private func makeAppIconWithBadge(size: CGFloat, symbolName: String, badgeBg: NSColor) -> NSView {
        let dark = isDarkMode
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView(image: DialogCardView.t3Icon)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(iconView)

        let badgeSize: CGFloat = size >= 40 ? 18 : 16
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = badgeSize / 2
        badge.layer?.borderWidth = 1.5
        badge.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(badge)

        let glyph = NSImageView()
        glyph.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(glyph)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            badge.layer?.backgroundColor = badgeBg.cgColor
            badge.layer?.borderColor = (dark ? NSColor(white: 0.14, alpha: 0.95) : NSColor.white.withAlphaComponent(0.95)).cgColor
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: size >= 40 ? 8.5 : 7.5, weight: .bold)
                glyph.image = img.withSymbolConfiguration(cfg)
                glyph.contentTintColor = .white
            }
        }

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: size + 2),
            container.heightAnchor.constraint(equalToConstant: size + 2),

            iconView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            iconView.topAnchor.constraint(equalTo: container.topAnchor),
            iconView.widthAnchor.constraint(equalToConstant: size),
            iconView.heightAnchor.constraint(equalToConstant: size),

            badge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: 1),
            badge.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: 1),
            badge.widthAnchor.constraint(equalToConstant: badgeSize),
            badge.heightAnchor.constraint(equalToConstant: badgeSize),

            glyph.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])

        return container
    }

    private func renderSingleItem(_ item: QueueItem, isReminder: Bool, isExpanded: Bool) {
        self.singleItem = item
        let symbolName: String
        let badgeBg: NSColor
        if isReminder {
            symbolName = "clock.fill"
            badgeBg = .systemIndigo
        } else {
            switch item.kind {
            case .ready: symbolName = "checkmark"; badgeBg = .controlAccentColor
            case .approval: symbolName = "exclamationmark.shield.fill"; badgeBg = .systemOrange
            case .input: symbolName = "questionmark"; badgeBg = .systemOrange
            case .secret: symbolName = "key.fill"; badgeBg = .systemOrange
            }
        }

        let iconBlock = makeAppIconWithBadge(size: 44, symbolName: symbolName, badgeBg: badgeBg)
        let reminderPill = isReminder ? makePill(text: "Reminder", accentIndigo: true) : nil

        let headerCard = SingleHeaderCardView(
            item: item,
            isReminder: isReminder,
            isExpanded: isExpanded,
            iconBlock: iconBlock,
            reminderPill: reminderPill,
            detailText: singleDetailText(for: item)
        )
        headerCard.onToggleExpand = { [weak self] id in
            self?.onToggleExpand?(id)
        }
        self.singleHeaderCard = headerCard
        bodyContainer.addSubview(headerCard)

        var constraints: [NSLayoutConstraint] = [
            headerCard.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            headerCard.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: -2),
            headerCard.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: 2),
        ]

        if isExpanded {
            let isLoading = isValidT3ThreadId(item.id) && !loadedMessageIds.contains(item.id)
            let detailPanel = MessageReplyPanelView(
                item: item,
                draft: draftsByThreadId[item.id] ?? "",
                isLoadingMessage: isLoading,
                isSending: sendingThreadIds.contains(item.id),
                errorText: errorByThreadId[item.id],
                isSingleMode: true,
                contentWidth: kSinglePanelWidth - 32
            )
            detailPanel.onDraftChange = { [weak self] tid, text in
                self?.onDraftChange?(tid, text)
            }
            detailPanel.onSendReply = { [weak self] tid, msg in
                self?.onSendReply?(tid, msg)
            }
            detailPanel.onHeightChange = { [weak self] in
                self?.onRequestResize?()
            }
            detailPanel.onEscapeFromInput = { [weak self] in
                self?.onEscapeFromInput?()
            }
            self.singleDetailPanel = detailPanel
            bodyContainer.addSubview(detailPanel)

            constraints.append(contentsOf: [
                detailPanel.topAnchor.constraint(equalTo: headerCard.bottomAnchor, constant: 10),
                detailPanel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
                detailPanel.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                detailPanel.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            ])
        } else {
            constraints.append(headerCard.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor))
        }

        NSLayoutConstraint.activate(constraints)
    }

    private func renderMultipleItems(_ items: [QueueItem], isReminder: Bool, expandedThreadId: String?) {
        let approvalCount = items.filter { $0.kind == .approval }.count
        let inputCount = items.filter { $0.kind == .input || $0.kind == .secret }.count
        let readyCount = items.filter { $0.kind == .ready }.count
        let needsAttentionCount = approvalCount + inputCount

        let symbolName = isReminder ? "clock.fill" : (approvalCount > 0 ? "exclamationmark.shield.fill" : (inputCount > 0 ? "exclamationmark" : "checkmark"))
        let badgeBg: NSColor = isReminder ? .systemIndigo : (needsAttentionCount > 0 ? .systemOrange : .controlAccentColor)
        let iconBlock = makeAppIconWithBadge(size: 36, symbolName: symbolName, badgeBg: badgeBg)

        let headingLabel = NSTextField(labelWithString: "\(items.count) Threads Waiting")
        headingLabel.font = NSFont.systemFont(ofSize: 14.5, weight: .semibold)
        headingLabel.textColor = .labelColor
        headingLabel.lineBreakMode = .byTruncatingTail
        headingLabel.maximumNumberOfLines = 1

        var headerViews: [NSView] = [headingLabel]
        if isReminder {
            headerViews.append(makePill(text: "Reminder", accentIndigo: true))
        }
        let headingRow = NSStackView(views: headerViews)
        headingRow.orientation = .horizontal
        headingRow.alignment = .centerY
        headingRow.spacing = 7
        headingRow.setHuggingPriority(.required, for: .vertical)

        var summaryParts: [String] = []
        if approvalCount > 0 {
            summaryParts.append("\(approvalCount) \(approvalCount == 1 ? "needs approval" : "need approval")")
        }
        if inputCount > 0 {
            summaryParts.append("\(inputCount) \(inputCount == 1 ? "needs input" : "need input")")
        }
        if readyCount > 0 {
            summaryParts.append("\(readyCount) \(readyCount == 1 ? "response ready" : "responses ready")")
        }
        let hasReplyable = items.contains { ($0.kind == .ready || $0.kind == .input) && isValidT3ThreadId($0.id) }
        let hasExpandableDetails = items.contains { item in
            let hasMsg = !(item.lastMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasTruncWf = (item.waitingFor?.count ?? 0) > 44
            return hasMsg || hasTruncWf
        }
        if hasReplyable {
            summaryParts.append("Click a thread to view & reply")
        } else if hasExpandableDetails {
            summaryParts.append("Click a thread for details")
        }
        let summaryLabel = NSTextField(labelWithString: summaryParts.joined(separator: " · "))
        summaryLabel.font = NSFont.systemFont(ofSize: 11.8, weight: .regular)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let headerText = NSStackView(views: [headingRow, summaryLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 2
        headerText.setHuggingPriority(.required, for: .vertical)
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(iconBlock)
        headerView.addSubview(headerText)

        let rowSpacing: CGFloat = 6
        let rowWidth: CGFloat = kMultiPanelWidth - 32

        let scrollView = ThreadListScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .legacy
        scrollView.verticalScroller = SmoothThickScroller()
        scrollView.verticalScrollElasticity = .none
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let docContainer = FlippedStackContainer(
            frame: NSRect(x: 0, y: 0, width: rowWidth, height: 120)
        )
        docContainer.autoresizingMask = []

        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = rowSpacing
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        var createdRows: [ThreadRowView] = []
        for item in items {
            let expanded = (expandedThreadId == item.id)
            let isLoading = isValidT3ThreadId(item.id) && !loadedMessageIds.contains(item.id)
            let row = ThreadRowView(
                item: item,
                isExpanded: expanded,
                draft: draftsByThreadId[item.id] ?? "",
                isLoadingMessage: isLoading,
                isSending: sendingThreadIds.contains(item.id),
                errorText: errorByThreadId[item.id],
                rowWidth: rowWidth - 14,
                onDraftChange: { [weak self] tid, text in
                    self?.onDraftChange?(tid, text)
                },
                onSendReply: { [weak self] tid, msg in
                    self?.onSendReply?(tid, msg)
                },
                onHeightChange: { [weak self] in
                    self?.refreshMultiScrollHeight()
                    self?.onRequestResize?()
                },
                onEscapeFromInput: { [weak self] in
                    self?.onEscapeFromInput?()
                }
            )
            row.translatesAutoresizingMaskIntoConstraints = false
            row.onToggleExpand = { [weak self] id in self?.onToggleExpand?(id) }
            row.onDismiss = { [weak self] id in self?.onDismissItem?(id) }
            rowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            createdRows.append(row)
        }
        self.rowViews = createdRows
        self.multiRowsStack = rowsStack
        scrollView.managedStack = rowsStack

        docContainer.addSubview(rowsStack)
        scrollView.documentView = docContainer

        bodyContainer.addSubview(headerView)
        bodyContainer.addSubview(scrollView)

        let scrollHeightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 120)
        scrollHeightConstraint.priority = .defaultHigh
        self.multiScrollView = scrollView
        self.multiScrollHeightConstraint = scrollHeightConstraint

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 2),
            headerView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -2),

            iconBlock.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            iconBlock.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            iconBlock.topAnchor.constraint(greaterThanOrEqualTo: headerView.topAnchor),
            iconBlock.bottomAnchor.constraint(lessThanOrEqualTo: headerView.bottomAnchor),

            headerText.leadingAnchor.constraint(equalTo: iconBlock.trailingAnchor, constant: 11),
            headerText.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            headerText.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            headerText.topAnchor.constraint(greaterThanOrEqualTo: headerView.topAnchor),
            headerText.bottomAnchor.constraint(lessThanOrEqualTo: headerView.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            scrollHeightConstraint,

            // Pin top/leading/trailing ONLY — docContainer height tracks rowsStack.fittingSize without conflict
            rowsStack.topAnchor.constraint(equalTo: docContainer.topAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: docContainer.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: docContainer.trailingAnchor),
        ])

        refreshMultiScrollHeight()
        let clampedInitialY = min(max(0, docContainer.frame.height - scrollHeightConstraint.constant), max(0, savedMultiScrollY))
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedInitialY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func updateChromeAppearance() {
        let dark = isDarkMode
        effectiveAppearance.performAsCurrentDrawingAppearance {
            borderView.layer?.borderColor = dark
                ? NSColor.white.withAlphaComponent(0.16).cgColor
                : NSColor.black.withAlphaComponent(0.10).cgColor
            separator.layer?.backgroundColor = dark
                ? NSColor.white.withAlphaComponent(0.10).cgColor
                : NSColor.black.withAlphaComponent(0.08).cgColor
        }
    }
}

// MARK: - App Controller

@MainActor
final class AgentNotifyController: NSObject, NSApplicationDelegate {
    private let options: CLIOptions
    private var prefs: Preferences
    private var lastPrefsModDate: Date?
    private var soundOverrideMuted: Bool
    private var soundOverrideName: String?
    private var idleOverrideDisabled: Bool
    private var idleOverrideMinutes: Int?
    private var currentSound: NSSound?
    private var lastSoundPlayedAt: TimeInterval = 0
    private static let soundCooldown: TimeInterval = 1.5

    private var panel: FloatingDialogPanel?
    private var cardView: DialogCardView?
    private var snoozeTimer: Timer?
    private var nextSnoozeFireDate: Date?
    private var idleCheckTimer: Timer?
    private var backgroundTimerActivity: NSObjectProtocol?
    private var isVerifyingIdlePromotion = false
    private var idleVerifyGeneration: UInt64 = 0
    private var isHidingForSnooze = false
    private var hideGeneration: UInt64 = 0
    private var isVerifyingSnoozeFire = false
    private var hasDeferredMaturedReminders = false
    private var snoozeVerifyGeneration: UInt64 = 0
    private var clockTimer: Timer?
    private var statusPollTimer: Timer?
    private var isReconcilingStatus = false
    private var isDismissing = false
    private var isReminder = false
    private var isPresentingSettingsAlert = false
    private var suppressT3ActivationUntil: TimeInterval = 0

    private var currentItems: [QueueItem] = []
    private var expandedThreadId: String? = nil
    private var draftsByThreadId: [String: String] = [:]
    private var loadedMessageIds = Set<String>()
    private var sawPendingRequestIds = Set<String>()
    private var sendingThreadIds = Set<String>()
    private var errorByThreadId: [String: String] = [:]

    private var sigTermSource: DispatchSourceSignal?
    private var sigUsr1Source: DispatchSourceSignal?

    init(options: CLIOptions) {
        self.options = options
        self.prefs = Preferences.load()
        self.lastPrefsModDate = Preferences.modificationDate()
        self.soundOverrideMuted = options.disableSound
        self.soundOverrideName = options.soundName
        self.idleOverrideDisabled = options.disableIdleNotify
        self.idleOverrideMinutes = options.idleMinutesOverride
        super.init()
    }

    private var isSoundEnabled: Bool {
        !soundOverrideMuted && prefs.soundEnabled
    }

    private var activeSoundName: String {
        soundOverrideName ?? prefs.soundName
    }

    private var isIdleNotifyEnabled: Bool {
        if idleOverrideDisabled { return false }
        if idleOverrideMinutes != nil { return true }
        return prefs.notifyWhenIdle
    }

    private var activeIdleMinutes: Int {
        idleOverrideMinutes ?? prefs.idleMinutes
    }

    private var effectiveIdleThresholdSeconds: TimeInterval {
        TimeInterval(activeIdleMinutes * options.idleScaleSeconds)
    }

    private var isIdleEligibleNow: Bool {
        guard isIdleNotifyEnabled else { return false }
        return currentSystemIdleSeconds() >= effectiveIdleThresholdSeconds
    }

    private func savePrefsAndSyncUI() {
        prefs.save()
        lastPrefsModDate = Preferences.modificationDate()
        cardView?.remindButton.selectedMinutes = prefs.remindMinutes
        syncSoundButtonState()
        syncSettingsButtonState()
    }

    private func reloadPrefsFromDiskIfChanged() {
        let currentMod = Preferences.modificationDate()
        guard currentMod != lastPrefsModDate else { return }
        lastPrefsModDate = currentMod
        prefs = Preferences.load()
        // Explicit on-disk updates (e.g. via CLI --set-idle-*) take precedence over inherited overrides.
        idleOverrideDisabled = false
        idleOverrideMinutes = nil
        cardView?.remindButton.selectedMinutes = prefs.remindMinutes
        syncSoundButtonState()
        syncSettingsButtonState()
    }

    private func syncSoundButtonState() {
        cardView?.soundButton.isSoundEnabled = isSoundEnabled
        cardView?.soundButton.selectedSoundName = activeSoundName
        cardView?.settingsButton.isSoundEnabled = isSoundEnabled
        cardView?.settingsButton.selectedSoundName = activeSoundName
    }

    private func syncSettingsButtonState() {
        cardView?.settingsButton.isIdleNotifyEnabled = isIdleNotifyEnabled
        cardView?.settingsButton.selectedIdleMinutes = activeIdleMinutes
        cardView?.settingsButton.isSoundEnabled = isSoundEnabled
        cardView?.settingsButton.selectedSoundName = activeSoundName
    }

    private func handleToggleSoundAction() {
        if isSoundEnabled {
            prefs.soundEnabled = false
            savePrefsAndSyncUI()
        } else {
            soundOverrideMuted = false
            prefs.soundEnabled = true
            savePrefsAndSyncUI()
            playNotificationSound(forcePreview: true)
        }
    }

    private func handleSelectSoundAction(_ name: String) {
        soundOverrideMuted = false
        soundOverrideName = nil
        prefs.soundName = name
        prefs.soundEnabled = true
        savePrefsAndSyncUI()
    }

    private func handlePreviewSoundAction(_ name: String) {
        playNotificationSound(named: name, forcePreview: true)
    }

    private func handleToggleIdleNotifyAction() {
        let nextEnabled = !isIdleNotifyEnabled
        idleOverrideDisabled = false
        idleOverrideMinutes = nil
        prefs.notifyWhenIdle = nextEnabled
        savePrefsAndSyncUI()
        applyIdlePreferenceChange()
    }

    private func handleSelectIdleMinutesAction(_ minutes: Int) {
        idleOverrideDisabled = false
        idleOverrideMinutes = nil
        prefs.idleMinutes = Preferences.clampedIdleMinutes(minutes)
        prefs.notifyWhenIdle = true
        savePrefsAndSyncUI()
        applyIdlePreferenceChange()
    }

    private func applyIdlePreferenceChange() {
        let allItems = Store.withLock { Store.loadQueueUnlocked() }
        if !isIdleNotifyEnabled {
            let pending = Store.idlePendingItems(from: allItems)
            if !pending.isEmpty {
                let remaining = removeIdlePendingItems(ids: Set(pending.map(\.id)))
                updateIdleMonitorState(from: remaining)
                return
            }
        }
        updateIdleMonitorState(from: allItems)
    }

    private func promptForCustomIdleMinutes() {
        let alert = NSAlert()
        alert.messageText = "Idle Time Before Notifying"
        alert.informativeText = "Show notifications while \(kT3AppName) is open after the computer has been idle for this many minutes (\(Preferences.minIdleMinutes)–\(Preferences.maxIdleMinutes)):"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        let input = NSTextField(frame: NSRect(x: 0, y: 2, width: 96, height: 24))
        input.stringValue = "\(activeIdleMinutes)"
        input.placeholderString = "\(kDefaultIdleMinutes)"
        input.alignment = .right

        let suffix = NSTextField(labelWithString: "minutes")
        suffix.frame = NSRect(x: 104, y: 5, width: 104, height: 18)
        suffix.font = NSFont.systemFont(ofSize: 13)
        suffix.textColor = .secondaryLabelColor

        accessory.addSubview(input)
        accessory.addSubview(suffix)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = input
        alert.window.level = .modalPanel

        isPresentingSettingsAlert = true
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        isPresentingSettingsAlert = false
        suppressT3ActivationUntil = Date().timeIntervalSince1970 + 0.6

        guard response == .alertFirstButtonReturn else { return }

        let trimmed = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mins = Int(trimmed), mins >= Preferences.minIdleMinutes else { return }
        handleSelectIdleMinutesAction(mins)
    }

    private func playNotificationSound(named overrideName: String? = nil, forcePreview: Bool = false) {
        guard forcePreview || isSoundEnabled else { return }
        let now = Date().timeIntervalSince1970
        if !forcePreview && (now - lastSoundPlayedAt) < Self.soundCooldown {
            return
        }
        if !forcePreview {
            lastSoundPlayedAt = now
        }

        let preferredName = overrideName ?? activeSoundName
        let systemPath = "/System/Library/Sounds/\(preferredName).aiff"
        let baseSound: NSSound?
        if FileManager.default.fileExists(atPath: systemPath),
           let fileSound = NSSound(contentsOfFile: systemPath, byReference: true) {
            baseSound = fileSound
        } else {
            baseSound = NSSound(named: NSSound.Name(preferredName))
                ?? (preferredName != kDefaultSoundName ? NSSound(named: NSSound.Name(kDefaultSoundName)) : nil)
        }
        guard let baseSound else { return }
        if let copy = baseSound.copy() as? NSSound {
            currentSound?.stop()
            currentSound = copy
            copy.play()
        } else {
            baseSound.stop()
            currentSound = baseSound
            baseSound.play()
        }
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !options.forceShow && !isT3Running() {
            Store.clearAllItems()
            Darwin.exit(0)
        }

        let initialItems: [QueueItem]
        if !options.forceShow && isT3Frontmost() && !isIdleEligibleNow {
            if isIdleNotifyEnabled {
                initialItems = Store.clearActiveItemsKeepingDeferred()
            } else {
                initialItems = Store.clearActiveAndIdlePendingKeepingSnoozed()
            }
            if initialItems.isEmpty {
                Darwin.exit(0)
            }
        } else {
            initialItems = Store.withLock { Store.loadQueueUnlocked() }
            if initialItems.isEmpty {
                Darwin.exit(0)
            }
        }

        installEditMenu()

        signal(SIGTERM, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.terminateImmediately(clearQueue: false)
        }
        termSrc.resume()
        self.sigTermSource = termSrc

        signal(SIGUSR1, SIG_IGN)
        let usr1Src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1Src.setEventHandler { [weak self] in
            self?.handleQueueReloadSignal()
        }
        usr1Src.resume()
        self.sigUsr1Source = usr1Src

        Store.claimExclusiveDaemon()

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        let allItems = Store.withLock { Store.loadQueueUnlocked() }
        if allItems.isEmpty {
            terminateImmediately(clearQueue: false)
            return
        }

        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)

        let activeItems = Store.activeItems(from: allItems)
        if !activeItems.isEmpty && (options.forceShow || !isT3Frontmost() || isIdleEligibleNow) {
            let allReminded = activeItems.allSatisfy { $0.isReminded == true }
            presentOrUpdatePanel(items: activeItems, isReminder: allReminded, animateEntrance: true, anchorTop: false)
            enrichQueueInBackground(pruneRunningIfOlderThan: 5.0)
        } else if activeItems.isEmpty
            && Store.snoozedItems(from: allItems).isEmpty
            && (Store.idlePendingItems(from: allItems).isEmpty || !isIdleNotifyEnabled) {
            terminateImmediately(clearQueue: false)
        }
    }

    private func handleQueueReloadSignal() {
        guard !isDismissing else { return }
        reloadPrefsFromDiskIfChanged()

        var allItems = Store.withLock { Store.loadQueueUnlocked() }
        if !isIdleNotifyEnabled {
            let pending = Store.idlePendingItems(from: allItems)
            if !pending.isEmpty {
                allItems = removeIdlePendingItems(ids: Set(pending.map(\.id)))
            }
        }
        if allItems.isEmpty {
            fadeOutAndExit(clearQueue: false)
            return
        }

        // Re-fetch messages for any newly updated items whose lastMessage was cleared
        for item in allItems where item.lastMessage == nil {
            loadedMessageIds.remove(item.id)
        }

        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)

        let activeItems = Store.activeItems(from: allItems)
        if activeItems.isEmpty {
            if panel?.isVisible == true {
                hidePanelAndKeepSnoozing(allItems: allItems)
            } else {
                currentItems = []
            }
            return
        }

        if !options.forceShow && !isT3Running() {
            terminateImmediately(clearQueue: true)
            return
        }

        let panelActivelyVisible = (panel?.isVisible == true && !isHidingForSnooze)
        if !options.forceShow && isT3Frontmost() && !isIdleEligibleNow && !panelActivelyVisible {
            // Clear any active items that raced with T3 Code activation while panel wasn't visible,
            // while keeping snoozed reminders and idle-pending items intact.
            let kept = Store.clearActiveItemsKeepingDeferred()
            if kept.isEmpty {
                fadeOutAndExit(clearQueue: false)
            } else {
                hidePanelAndKeepSnoozing(allItems: kept)
            }
            return
        }

        let previousById = Dictionary(uniqueKeysWithValues: currentItems.map { ($0.id, $0) })
        let hasNewOrUpdatedAlert = activeItems.contains { item in
            guard let prev = previousById[item.id] else { return true }
            return item.updatedAt > prev.updatedAt + 0.01 || item.kind.priority < prev.kind.priority
        }
        hideGeneration &+= 1
        isHidingForSnooze = false

        let allReminded = activeItems.allSatisfy { $0.isReminded == true }
        presentOrUpdatePanel(
            items: activeItems,
            isReminder: allReminded,
            animateEntrance: !panelActivelyVisible,
            anchorTop: panelActivelyVisible
        )
        if panelActivelyVisible && hasNewOrUpdatedAlert {
            playNotificationSound()
        }
        enrichQueueInBackground(pruneRunningIfOlderThan: 5.0)
    }

    private func syncCardState(_ card: DialogCardView) {
        card.draftsByThreadId = draftsByThreadId
        card.loadedMessageIds = loadedMessageIds
        card.sendingThreadIds = sendingThreadIds
        card.errorByThreadId = errorByThreadId
    }

    private func presentOrUpdatePanel(items: [QueueItem], isReminder: Bool, animateEntrance: Bool, anchorTop: Bool) {
        self.isReminder = isReminder
        self.currentItems = items

        if let exp = expandedThreadId, !items.contains(where: { $0.id == exp }) {
            self.expandedThreadId = nil
        }

        if panel == nil {
            let card = DialogCardView(prefs: prefs)
            card.dismissButton.onClick = { [weak self] in
                self?.dismissVisibleItems()
            }
            card.showAppButton.onClick = { [weak self] in
                self?.focusT3CodeAndDismissVisible()
            }
            card.onOpenApp = { [weak self] in
                self?.focusT3CodeAndDismissVisible()
            }
            card.onDismissItem = { [weak self] id in
                self?.dismissSingleThread(id: id)
            }
            card.onToggleExpand = { [weak self] id in
                self?.toggleExpandThread(id: id)
            }
            card.onDraftChange = { [weak self] tid, text in
                self?.draftsByThreadId[tid] = text
                if self?.errorByThreadId[tid] != nil {
                    self?.errorByThreadId.removeValue(forKey: tid)
                }
            }
            card.onSendReply = { [weak self] tid, message in
                self?.sendReply(threadId: tid, message: message)
            }
            card.onRequestResize = { [weak self] in
                self?.resizePanelToFit(animated: false, anchorTop: true)
            }
            card.onEscapeFromInput = { [weak self] in
                self?.panel?.makeFirstResponder(nil)
            }
            card.remindButton.onRemind = { [weak self] minutes in
                self?.scheduleSnooze(minutes: minutes)
            }
            card.remindButton.onSelectMinutes = { [weak self] minutes in
                guard let self else { return }
                self.prefs.remindMinutes = minutes
                self.savePrefsAndSyncUI()
                self.scheduleSnooze(minutes: minutes)
            }
            card.soundButton.onToggle = { [weak self] in
                self?.handleToggleSoundAction()
            }
            card.soundButton.onSelectSound = { [weak self] name in
                self?.handleSelectSoundAction(name)
            }
            card.soundButton.onPreviewSound = { [weak self] name in
                self?.handlePreviewSoundAction(name)
            }
            card.settingsButton.onToggleIdleNotify = { [weak self] in
                self?.handleToggleIdleNotifyAction()
            }
            card.settingsButton.onSelectIdleMinutes = { [weak self] minutes in
                self?.handleSelectIdleMinutesAction(minutes)
            }
            card.settingsButton.onRequestCustomIdleMinutes = { [weak self] in
                self?.promptForCustomIdleMinutes()
            }
            card.settingsButton.onToggleSound = { [weak self] in
                self?.handleToggleSoundAction()
            }
            card.settingsButton.onSelectSound = { [weak self] name in
                self?.handleSelectSoundAction(name)
            }
            card.settingsButton.onPreviewSound = { [weak self] name in
                self?.handlePreviewSoundAction(name)
            }

            let p = FloatingDialogPanel(
                contentRect: NSRect(x: 0, y: 0, width: kSinglePanelWidth, height: 220),
                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.hidesOnDeactivate = false
            p.contentView = card
            p.onEscape = { [weak self] in self?.dismissVisibleItems() }
            p.onReturn = { [weak self] in self?.focusT3CodeAndDismissVisible() }

            self.cardView = card
            self.panel = p
        }

        guard let panel, let cardView else { return }
        cardView.remindButton.selectedMinutes = prefs.remindMinutes
        syncSoundButtonState()
        syncSettingsButtonState()
        syncCardState(cardView)

        // Capture focused reply editor state in case a rebuild is required while typing
        var focusedThreadId: String? = nil
        var focusedSelection: NSRange? = nil
        if let activeReply = panel.firstResponder as? ReplyTextView {
            focusedThreadId = activeReply.threadId
            focusedSelection = activeReply.selectedRange()
            draftsByThreadId[activeReply.threadId] = activeReply.string
            cardView.draftsByThreadId = draftsByThreadId
        }

        let updatedInPlace = !animateEntrance
            && panel.isVisible
            && cardView.updateInPlaceIfSameStructure(
                items: items,
                isReminder: isReminder,
                expandedThreadId: expandedThreadId
            )

        if !updatedInPlace {
            cardView.render(items: items, isReminder: isReminder, expandedThreadId: expandedThreadId)
            if let focusedThreadId,
               let restored = cardView.activeReplyView(for: focusedThreadId)?.replyTextView {
                panel.makeFirstResponder(restored)
                if let sel = focusedSelection {
                    let maxLen = (restored.string as NSString).length
                    let clampedLoc = min(sel.location, maxLen)
                    let clampedLen = min(sel.length, maxLen - clampedLoc)
                    restored.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
                }
            }
        }

        let size = computePanelSize(for: cardView, itemCount: items.count)
        let targetOrigin: NSPoint
        if anchorTop && panel.isVisible && !animateEntrance {
            targetOrigin = topAnchoredOrigin(for: size, currentFrame: panel.frame, screen: panel.screen)
        } else {
            targetOrigin = centeredOrigin(
                for: size,
                preferredScreen: panel.isVisible ? panel.screen : nil
            )
        }
        let targetFrame = NSRect(origin: targetOrigin, size: size)

        startClockTimer()

        if animateEntrance || !panel.isVisible {
            let startOrigin = NSPoint(x: targetOrigin.x, y: targetOrigin.y + 10)
            panel.setFrame(NSRect(origin: startOrigin, size: size), display: true)
            cardView.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
            cardView.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()

            playNotificationSound()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
                panel.animator().setFrameOrigin(targetOrigin)
            }
        } else {
            applyTargetFrame(targetFrame, animated: !updatedInPlace)
        }
    }

    private func resizePanelToFit(animated: Bool, anchorTop: Bool) {
        guard let panel, let cardView, panel.isVisible else { return }
        let size = computePanelSize(for: cardView, itemCount: currentItems.count)
        let origin = anchorTop
            ? topAnchoredOrigin(for: size, currentFrame: panel.frame, screen: panel.screen)
            : centeredOrigin(for: size, preferredScreen: panel.screen)
        applyTargetFrame(NSRect(origin: origin, size: size), animated: animated)
    }

    private func applyTargetFrame(_ targetFrame: NSRect, animated: Bool) {
        guard let panel, let cardView else { return }
        let frameChanged = abs(panel.frame.width - targetFrame.width) > 0.5
            || abs(panel.frame.height - targetFrame.height) > 0.5
            || abs(panel.frame.origin.x - targetFrame.origin.x) > 0.5
            || abs(panel.frame.origin.y - targetFrame.origin.y) > 0.5

        if frameChanged && animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, let panel = self.panel, let cardView = self.cardView else { return }
                    cardView.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
                    cardView.layoutSubtreeIfNeeded()
                    cardView.finalizePostLayoutScroll()
                    panel.invalidateShadow()
                }
            })
        } else if frameChanged {
            panel.setFrame(targetFrame, display: true)
            cardView.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
            cardView.layoutSubtreeIfNeeded()
            cardView.finalizePostLayoutScroll()
            panel.invalidateShadow()
        } else {
            cardView.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
            cardView.needsLayout = true
            cardView.layoutSubtreeIfNeeded()
            cardView.finalizePostLayoutScroll()
            panel.invalidateShadow()
        }
    }

    private func computePanelSize(for card: DialogCardView, itemCount: Int) -> NSSize {
        let targetWidth: CGFloat = itemCount > 1 ? kMultiPanelWidth : kSinglePanelWidth
        if abs(card.frame.width - targetWidth) > 0.5 {
            card.frame.size.width = targetWidth
        }
        if itemCount > 1 {
            card.refreshMultiScrollHeight()
        }
        card.layoutSubtreeIfNeeded()
        let fit = card.fittingSize
        let screenMax = (panel?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 900) - 48
        let maxHeight = min(640, max(260, floor(screenMax)))
        let height = max(136, min(maxHeight, ceil(fit.height)))
        return NSSize(width: targetWidth, height: height)
    }

    private func centeredOrigin(for size: NSSize, preferredScreen: NSScreen? = nil) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = preferredScreen
            ?? NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let visible = screen?.visibleFrame else {
            return NSPoint(x: 400, y: 400)
        }

        let x = round(visible.midX - size.width / 2)
        let y = round(visible.midY - size.height / 2)
        return NSPoint(x: x, y: y)
    }

    private func topAnchoredOrigin(for size: NSSize, currentFrame: NSRect, screen: NSScreen?) -> NSPoint {
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = round(currentFrame.midX - size.width / 2)
        let clampedX = min(max(x, visible.minX + 12), visible.maxX - size.width - 12)
        let topY = currentFrame.maxY
        var y = round(topY - size.height)
        if y < visible.minY + 12 {
            y = visible.minY + 12
        }
        if y + size.height > visible.maxY - 12 {
            y = visible.maxY - size.height - 12
        }
        return NSPoint(x: clampedX, y: y)
    }

    private func toggleExpandThread(id: String) {
        if expandedThreadId == id {
            expandedThreadId = nil
        } else {
            expandedThreadId = id
        }
        presentOrUpdatePanel(items: currentItems, isReminder: isReminder, animateEntrance: false, anchorTop: true)

        // Focus reply input if user expanded a thread and no message is still needed to unlock it
        if let exp = expandedThreadId, !loadedMessageIds.contains(exp) {
            enrichQueueInBackground(pruneRunningIfOlderThan: 5.0)
        }
    }

    private func sendReply(threadId: String, message: String) {
        guard !sendingThreadIds.contains(threadId) else { return }
        sendingThreadIds.insert(threadId)
        errorByThreadId.removeValue(forKey: threadId)
        cardView?.activeReplyView(for: threadId)?.setSending(true)
        cardView?.activeReplyView(for: threadId)?.setError(nil)

        let cliPath = options.t3CLIPath
        Task.detached(priority: .userInitiated) {
            let result = sendT3ThreadReply(threadId: threadId, message: message, cliPath: cliPath)
            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                self.sendingThreadIds.remove(threadId)

                if result.ok {
                    self.draftsByThreadId.removeValue(forKey: threadId)
                    self.errorByThreadId.removeValue(forKey: threadId)
                    if self.expandedThreadId == threadId {
                        self.expandedThreadId = nil
                    }
                    let remainingAll = Store.removeItem(id: threadId)
                    let remainingActive = Store.activeItems(from: remainingAll)
                    if remainingAll.isEmpty {
                        self.fadeOutAndExit(clearQueue: false)
                    } else if remainingActive.isEmpty {
                        self.hidePanelAndKeepSnoozing(allItems: remainingAll)
                    } else {
                        let allReminded = remainingActive.allSatisfy { $0.isReminded == true }
                        self.presentOrUpdatePanel(items: remainingActive, isReminder: allReminded, animateEntrance: false, anchorTop: true)
                    }
                } else {
                    let errMsg = result.error ?? "Couldn't send reply."
                    self.errorByThreadId[threadId] = errMsg
                    if let view = self.cardView?.activeReplyView(for: threadId) {
                        view.setSending(false)
                        view.setError(errMsg)
                        self.resizePanelToFit(animated: false, anchorTop: true)
                    } else {
                        self.presentOrUpdatePanel(items: self.currentItems, isReminder: self.isReminder, animateEntrance: false, anchorTop: true)
                    }
                }
            }
        }
    }

    private func dismissSingleThread(id: String) {
        draftsByThreadId.removeValue(forKey: id)
        errorByThreadId.removeValue(forKey: id)
        if expandedThreadId == id { expandedThreadId = nil }
        let remainingAll = Store.removeItem(id: id)
        let remainingActive = Store.activeItems(from: remainingAll)
        if remainingAll.isEmpty {
            fadeOutAndExit(clearQueue: false)
        } else if remainingActive.isEmpty {
            hidePanelAndKeepSnoozing(allItems: remainingAll)
        } else {
            let allReminded = remainingActive.allSatisfy { $0.isReminded == true }
            presentOrUpdatePanel(items: remainingActive, isReminder: allReminded, animateEntrance: false, anchorTop: true)
        }
    }

    private func enrichQueueInBackground(pruneRunningIfOlderThan minAgeForPrune: TimeInterval) {
        let cliPath = options.t3CLIPath
        let forceShow = options.forceShow
        let previouslyObservedPending = sawPendingRequestIds
        let (snapshot, watchedMap) = Store.withLock { () -> ([QueueItem], [String: WatchedThread]) in
            let q = Store.activeItems(from: Store.loadQueueUnlocked())
            let w = Store.loadWatchedUnlocked()
            var map: [String: WatchedThread] = [:]
            for entry in w { map[entry.id] = entry }
            return (q, map)
        }
        guard !snapshot.isEmpty else { return }
        let snapshotUpdatedAt = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0.updatedAt) })

        Task.detached(priority: .utility) {
            let now = Date().timeIntervalSince1970

            struct EnrichResult: Sendable {
                let id: String
                let fetched: Bool
                let title: String?
                let lastMessage: String?
                let clearLastMessage: Bool
                let waitingFor: String?
                let provider: String?
                let upgradedKind: AlertKind?
                let sawPendingRequest: Bool
                let prune: Bool
            }

            let results: [EnrichResult] = await withTaskGroup(of: EnrichResult.self) { group in
                for item in snapshot {
                    let transcriptPath = watchedMap[item.id]?.transcriptPath
                    let hadObservedPending = previouslyObservedPending.contains(item.id)
                    group.addTask {
                        guard let details = fetchT3ThreadDetails(threadId: item.id, cliPath: cliPath, messageCount: 12),
                              let info = details.thread else {
                            return EnrichResult(
                                id: item.id, fetched: false, title: nil, lastMessage: nil,
                                clearLastMessage: false, waitingFor: nil, provider: nil,
                                upgradedKind: nil, sawPendingRequest: false, prune: false
                            )
                        }

                        var effectiveKind = item.kind
                        var upgradedKind: AlertKind? = nil
                        var prune = false
                        let pendingReqs = info.pendingRequestCount ?? 0

                        if !forceShow {
                            let age = now - item.updatedAt
                            if isThreadSuppressed(info) {
                                prune = true
                            } else if pendingReqs > 0 {
                                if item.kind == .ready {
                                    upgradedKind = .approval
                                    effectiveKind = .approval
                                }
                            } else if isThreadActivelyGoing(info) {
                                switch item.kind {
                                case .ready:
                                    if age >= minAgeForPrune { prune = true }
                                case .approval:
                                    if age >= max(minAgeForPrune, 3.0) { prune = true }
                                case .input, .secret:
                                    if hadObservedPending && age >= 2.0 { prune = true }
                                }
                            }
                        }

                        let title = Store.sanitizeSingleLine(info.title, maxLength: 90)
                        let msg = extractLastAssistantMessage(
                            from: details.messages,
                            kind: effectiveKind,
                            latestRunId: info.latestRunId
                        )
                        let prov = displayProviderName(info.providerInstanceId)
                        var waitingFor: String? = nil
                        if effectiveKind != .ready && (item.waitingFor == nil || item.waitingFor?.isEmpty == true) {
                            waitingFor = extractPendingActionFromTranscript(at: transcriptPath)
                        }

                        return EnrichResult(
                            id: item.id,
                            fetched: true,
                            title: title,
                            lastMessage: msg,
                            clearLastMessage: (msg == nil),
                            waitingFor: waitingFor,
                            provider: prov,
                            upgradedKind: upgradedKind,
                            sawPendingRequest: pendingReqs > 0,
                            prune: prune
                        )
                    }
                }
                var collected: [EnrichResult] = []
                for await r in group { collected.append(r) }
                return collected
            }

            var resolvedTitles: [String: String] = [:]
            var resolvedMessages: [String: String] = [:]
            var clearedMessageIds = Set<String>()
            var resolvedWaitingFor: [String: String] = [:]
            var resolvedProviders: [String: String] = [:]
            var fetchedIds = Set<String>()
            var observedPendingIds = Set<String>()
            var upgradedKinds: [String: AlertKind] = [:]
            var prunedIds = Set<String>()

            for r in results {
                if r.fetched { fetchedIds.insert(r.id) }
                if r.sawPendingRequest { observedPendingIds.insert(r.id) }
                if r.prune { prunedIds.insert(r.id); continue }
                if let t = r.title, !t.isEmpty { resolvedTitles[r.id] = t }
                if let m = r.lastMessage {
                    resolvedMessages[r.id] = m
                } else if r.clearLastMessage && r.fetched {
                    clearedMessageIds.insert(r.id)
                }
                if let wf = r.waitingFor, !wf.isEmpty { resolvedWaitingFor[r.id] = wf }
                if let p = r.provider { resolvedProviders[r.id] = p }
                if let k = r.upgradedKind { upgradedKinds[r.id] = k }
            }

            let updatedAll: [QueueItem]? = Store.withLock {
                var current = Store.loadQueueUnlocked()
                var changed = false
                current.removeAll { item in
                    guard item.snoozeUntil == nil && item.idlePendingSince == nil && prunedIds.contains(item.id) else { return false }
                    let snapTime = snapshotUpdatedAt[item.id] ?? .infinity
                    if item.updatedAt <= snapTime + 0.001 {
                        changed = true
                        return true
                    }
                    return false
                }
                for idx in current.indices {
                    let id = current[idx].id
                    let isStaleForEvent = current[idx].updatedAt > (snapshotUpdatedAt[id] ?? .infinity) + 0.001
                    if let newTitle = resolvedTitles[id], current[idx].title != newTitle || !current[idx].titleResolved {
                        current[idx].title = newTitle
                        current[idx].titleResolved = true
                        changed = true
                    }
                    if !isStaleForEvent {
                        if let newMsg = resolvedMessages[id], current[idx].lastMessage != newMsg {
                            current[idx].lastMessage = newMsg
                            changed = true
                        } else if clearedMessageIds.contains(id), current[idx].lastMessage != nil {
                            current[idx].lastMessage = nil
                            changed = true
                        }
                        if let newWf = resolvedWaitingFor[id], current[idx].waitingFor != newWf {
                            current[idx].waitingFor = newWf
                            changed = true
                        }
                        if let newKind = upgradedKinds[id], current[idx].kind != newKind {
                            current[idx].kind = newKind
                            changed = true
                        }
                    }
                    if let newProv = resolvedProviders[id], current[idx].provider != newProv {
                        current[idx].provider = newProv
                        changed = true
                    }
                }
                guard changed else { return nil }
                Store.saveQueueUnlocked(current)
                return Store.sortItems(current)
            }

            let finalFetchedIds = fetchedIds
            let finalObservedPendingIds = observedPendingIds
            let finalPrunedIds = prunedIds

            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                let hadNewFetch = !finalFetchedIds.isSubset(of: self.loadedMessageIds)
                self.loadedMessageIds.formUnion(finalFetchedIds)
                self.sawPendingRequestIds.formUnion(finalObservedPendingIds)
                self.sawPendingRequestIds.subtract(finalPrunedIds)

                if let updatedAll {
                    let updatedActive = Store.activeItems(from: updatedAll)
                    if updatedAll.isEmpty {
                        self.fadeOutAndExit(clearQueue: false)
                    } else if updatedActive.isEmpty {
                        if !self.isHidingForSnooze && self.panel?.isVisible == true {
                            self.hidePanelAndKeepSnoozing(allItems: updatedAll)
                        }
                    } else if !self.isHidingForSnooze && self.panel?.isVisible == true {
                        let allReminded = updatedActive.allSatisfy { $0.isReminded == true }
                        self.presentOrUpdatePanel(items: updatedActive, isReminder: allReminded, animateEntrance: false, anchorTop: true)
                    }
                } else if hadNewFetch, !self.isHidingForSnooze, self.panel?.isVisible == true, !self.currentItems.isEmpty {
                    // Stop showing "Loading last message…" even if the thread had no assistant messages yet
                    self.presentOrUpdatePanel(items: self.currentItems, isReminder: self.isReminder, animateEntrance: false, anchorTop: true)
                }
            }
        }
    }

    private func reconcileVisibleQueueInBackground() {
        guard !isDismissing, !options.forceShow, !isHidingForSnooze, panel?.isVisible == true, !isReconcilingStatus else { return }
        let snapshot = Store.withLock { Store.activeItems(from: Store.loadQueueUnlocked()) }
        guard !snapshot.isEmpty else { return }

        isReconcilingStatus = true
        let cliPath = options.t3CLIPath
        let previouslyObservedPending = sawPendingRequestIds
        let snapshotUpdatedAt = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0.updatedAt) })

        Task.detached(priority: .utility) {
            let now = Date().timeIntervalSince1970

            struct CheckResult: Sendable {
                let id: String
                let sawPending: Bool
                let upgradedKind: AlertKind?
                let prune: Bool
            }

            let results: [CheckResult] = await withTaskGroup(of: CheckResult.self) { group in
                for item in snapshot {
                    let hadObservedPending = previouslyObservedPending.contains(item.id)
                    group.addTask {
                        guard let info = fetchT3ThreadInfo(threadId: item.id, cliPath: cliPath) else {
                            return CheckResult(id: item.id, sawPending: false, upgradedKind: nil, prune: false)
                        }
                        let pendingReqs = info.pendingRequestCount ?? 0
                        let age = now - item.updatedAt
                        var prune = false
                        var upgradedKind: AlertKind? = nil

                        if isThreadSuppressed(info) {
                            prune = true
                        } else if pendingReqs > 0 {
                            if item.kind == .ready {
                                upgradedKind = .approval
                            }
                        } else if isThreadActivelyGoing(info) {
                            switch item.kind {
                            case .ready:
                                prune = true
                            case .approval:
                                if age >= 3.0 { prune = true }
                            case .input, .secret:
                                if hadObservedPending && age >= 2.0 { prune = true }
                            }
                        }
                        return CheckResult(
                            id: item.id,
                            sawPending: pendingReqs > 0,
                            upgradedKind: upgradedKind,
                            prune: prune
                        )
                    }
                }
                var collected: [CheckResult] = []
                for await r in group { collected.append(r) }
                return collected
            }

            var prunedIds = Set<String>()
            var observedPendingIds = Set<String>()
            var upgradedKinds: [String: AlertKind] = [:]
            for r in results {
                if r.sawPending { observedPendingIds.insert(r.id) }
                if r.prune { prunedIds.insert(r.id) }
                if let k = r.upgradedKind { upgradedKinds[r.id] = k }
            }

            let updatedAll: [QueueItem]? = Store.withLock {
                var current = Store.loadQueueUnlocked()
                var changed = false
                if !prunedIds.isEmpty {
                    let before = current.count
                    current.removeAll { item in
                        guard item.snoozeUntil == nil && item.idlePendingSince == nil && prunedIds.contains(item.id) else { return false }
                        let snapTime = snapshotUpdatedAt[item.id] ?? .infinity
                        return item.updatedAt <= snapTime + 0.001
                    }
                    if current.count != before { changed = true }
                }
                for idx in current.indices where current[idx].snoozeUntil == nil && current[idx].idlePendingSince == nil {
                    let id = current[idx].id
                    if let newKind = upgradedKinds[id],
                       current[idx].kind != newKind,
                       current[idx].updatedAt <= (snapshotUpdatedAt[id] ?? .infinity) + 0.001 {
                        current[idx].kind = newKind
                        changed = true
                    }
                }
                guard changed else { return nil }
                Store.saveQueueUnlocked(current)
                return Store.sortItems(current)
            }

            let finalObservedPendingIds = observedPendingIds
            let finalPrunedIds = prunedIds

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isReconcilingStatus = false
                guard !self.isDismissing else { return }
                self.sawPendingRequestIds.formUnion(finalObservedPendingIds)
                self.sawPendingRequestIds.subtract(finalPrunedIds)

                if let updatedAll {
                    let updatedActive = Store.activeItems(from: updatedAll)
                    if updatedAll.isEmpty {
                        self.fadeOutAndExit(clearQueue: false)
                    } else if updatedActive.isEmpty {
                        if !self.isHidingForSnooze && self.panel?.isVisible == true {
                            self.hidePanelAndKeepSnoozing(allItems: updatedAll)
                        }
                    } else if !self.isHidingForSnooze && self.panel?.isVisible == true {
                        let allReminded = updatedActive.allSatisfy { $0.isReminded == true }
                        self.presentOrUpdatePanel(items: updatedActive, isReminder: allReminded, animateEntrance: false, anchorTop: true)
                    }
                }
            }
        }
    }

    private func startClockTimer() {
        clockTimer?.invalidate()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.cardView?.refreshTimestamps()
            }
        }
        if !options.forceShow && statusPollTimer == nil {
            statusPollTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileVisibleQueueInBackground()
                }
            }
        }
    }

    private func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
        statusPollTimer?.invalidate()
        statusPollTimer = nil
    }

    private static let snoozeMaturityTolerance: TimeInterval = 0.25

    private func syncBackgroundTimerActivity() {
        let needsActivity = (snoozeTimer != nil || idleCheckTimer != nil || hasDeferredMaturedReminders)
        if needsActivity {
            if backgroundTimerActivity == nil {
                backgroundTimerActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "Waiting for agent-notify idle or reminder timer"
                )
            }
        } else if let token = backgroundTimerActivity {
            ProcessInfo.processInfo.endActivity(token)
            backgroundTimerActivity = nil
        }
    }

    private func rescheduleNextSnoozeTimer(from allItems: [QueueItem]) {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeFireDate = nil

        let now = Date().timeIntervalSince1970
        let snoozed = Store.snoozedItems(from: allItems)
        guard !snoozed.isEmpty else {
            hasDeferredMaturedReminders = false
            syncBackgroundTimerActivity()
            return
        }

        let matured = snoozed.filter { ($0.snoozeUntil ?? .infinity) <= now + Self.snoozeMaturityTolerance }
        let future = snoozed.filter { ($0.snoozeUntil ?? 0) > now + Self.snoozeMaturityTolerance }

        if !matured.isEmpty {
            if !options.forceShow && isT3Frontmost() && !isIdleEligibleNow {
                hasDeferredMaturedReminders = true
            } else if !isVerifyingSnoozeFire {
                DispatchQueue.main.async { [weak self] in
                    self?.handleSnoozeFired()
                }
            }
        } else {
            hasDeferredMaturedReminders = false
        }

        if let earliestFuture = future.compactMap(\.snoozeUntil).min() {
            let fireDate = Date(timeIntervalSince1970: earliestFuture)
            nextSnoozeFireDate = fireDate
            let delay = max(0.05, fireDate.timeIntervalSinceNow)
            snoozeTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    self?.handleSnoozeFired()
                }
            }
        }
        syncBackgroundTimerActivity()
    }

    private func stopIdleCheckTimer() {
        idleCheckTimer?.invalidate()
        idleCheckTimer = nil
        syncBackgroundTimerActivity()
    }

    private func updateIdleMonitorState(from allItems: [QueueItem]) {
        guard isIdleNotifyEnabled else {
            stopIdleCheckTimer()
            return
        }
        let pendingIdle = Store.idlePendingItems(from: allItems)
        let shouldMonitor = !pendingIdle.isEmpty || hasDeferredMaturedReminders
        guard shouldMonitor else {
            stopIdleCheckTimer()
            return
        }

        if idleCheckTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.handleIdleCheckTick()
                }
            }
            timer.tolerance = 0.2
            idleCheckTimer = timer
        }
        syncBackgroundTimerActivity()

        if isIdleEligibleNow {
            DispatchQueue.main.async { [weak self] in
                self?.handleIdleCheckTick()
            }
        }
    }

    private func removeIdlePendingItems(ids: Set<String>) -> [QueueItem] {
        guard !ids.isEmpty else { return Store.withLock { Store.loadQueueUnlocked() } }
        return Store.withLock {
            var current = Store.loadQueueUnlocked()
            current.removeAll { $0.isIdlePending && ids.contains($0.id) }
            Store.saveQueueUnlocked(current)
            return Store.sortItems(current)
        }
    }

    private func promoteIdlePendingItems(
        pendingIds: Set<String>,
        prunedIds: Set<String>,
        upgradedKinds: [String: AlertKind],
        snapshotUpdatedAt: [String: TimeInterval]
    ) -> (allItems: [QueueItem], promotedCount: Int) {
        Store.withLock {
            var current = Store.loadQueueUnlocked()
            var promotedCount = 0
            current.removeAll { item in
                guard item.isIdlePending && prunedIds.contains(item.id) else { return false }
                let snapTime = snapshotUpdatedAt[item.id] ?? .infinity
                return item.updatedAt <= snapTime + 0.001
            }
            for idx in current.indices {
                let id = current[idx].id
                guard current[idx].isIdlePending && pendingIds.contains(id) else { continue }
                let snapTime = snapshotUpdatedAt[id] ?? .infinity
                guard current[idx].updatedAt <= snapTime + 0.001 else { continue }
                current[idx].idlePendingSince = nil
                if let newKind = upgradedKinds[id] {
                    current[idx].kind = newKind
                }
                promotedCount += 1
            }
            Store.saveQueueUnlocked(current)
            return (Store.sortItems(current), promotedCount)
        }
    }

    private func applyPromotedIdleItems(allItems: [QueueItem], promotedCount: Int) {
        if allItems.isEmpty {
            if panel?.isVisible == true {
                fadeOutAndExit(clearQueue: false)
            } else {
                terminateImmediately(clearQueue: false)
            }
            return
        }

        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)

        let activeItems = Store.activeItems(from: allItems)
        if activeItems.isEmpty {
            if panel?.isVisible == true {
                hidePanelAndKeepSnoozing(allItems: allItems)
            } else {
                currentItems = []
            }
            return
        }

        guard promotedCount > 0 || panel?.isVisible == true else { return }

        let panelActivelyVisible = (panel?.isVisible == true && !isHidingForSnooze)
        hideGeneration &+= 1
        isHidingForSnooze = false

        let allReminded = activeItems.allSatisfy { $0.isReminded == true }
        presentOrUpdatePanel(
            items: activeItems,
            isReminder: allReminded,
            animateEntrance: !panelActivelyVisible,
            anchorTop: panelActivelyVisible
        )
        if panelActivelyVisible && promotedCount > 0 {
            playNotificationSound()
        }
        enrichQueueInBackground(pruneRunningIfOlderThan: 0)
    }

    private func verifyAndPromoteIdlePendingItems(_ pendingItems: [QueueItem]) {
        guard !isDismissing, !isVerifyingIdlePromotion, !pendingItems.isEmpty else { return }
        idleVerifyGeneration &+= 1
        let verifyGen = idleVerifyGeneration
        isVerifyingIdlePromotion = true

        let cliPath = options.t3CLIPath
        let previouslyObservedPending = sawPendingRequestIds
        let pendingIds = Set(pendingItems.map(\.id))
        let snapshotUpdatedAt = Dictionary(uniqueKeysWithValues: pendingItems.map { ($0.id, $0.updatedAt) })

        Task.detached(priority: .userInitiated) {
            var prunedIds = Set<String>()
            var upgradedKinds: [String: AlertKind] = [:]
            var observedPendingIds = Set<String>()

            await withTaskGroup(of: (String, Bool, AlertKind?, Bool).self) { group in
                for item in pendingItems {
                    let hadObservedPending = previouslyObservedPending.contains(item.id)
                    group.addTask {
                        guard let info = fetchT3ThreadInfo(threadId: item.id, cliPath: cliPath) else {
                            return (item.id, false, nil, false)
                        }
                        let pendingReqs = info.pendingRequestCount ?? 0
                        if isThreadSuppressed(info) {
                            return (item.id, true, nil, false)
                        }
                        if pendingReqs > 0 {
                            return (item.id, false, item.kind == .ready ? .approval : nil, true)
                        }
                        if isThreadActivelyGoing(info) {
                            let shouldPrune = (item.kind == .ready || item.kind == .approval || hadObservedPending)
                            return (item.id, shouldPrune, nil, false)
                        }
                        return (item.id, false, nil, false)
                    }
                }
                for await (id, prune, upgrade, sawPending) in group {
                    if prune { prunedIds.insert(id) }
                    if let upgrade { upgradedKinds[id] = upgrade }
                    if sawPending { observedPendingIds.insert(id) }
                }
            }

            let finalObservedPendingIds = observedPendingIds
            let finalPrunedIds = prunedIds
            let finalUpgradedKinds = upgradedKinds

            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                if self.idleVerifyGeneration == verifyGen {
                    self.isVerifyingIdlePromotion = false
                }
                self.sawPendingRequestIds.formUnion(finalObservedPendingIds)
                self.sawPendingRequestIds.subtract(finalPrunedIds)

                if !self.options.forceShow && !self.isT3Running() {
                    self.terminateImmediately(clearQueue: true)
                    return
                }

                if !self.isIdleNotifyEnabled {
                    let remaining = self.removeIdlePendingItems(ids: pendingIds)
                    if remaining.isEmpty && self.panel?.isVisible != true {
                        self.terminateImmediately(clearQueue: false)
                        return
                    }
                    self.updateIdleMonitorState(from: remaining)
                    return
                }

                let (updatedAll, promotedCount) = self.promoteIdlePendingItems(
                    pendingIds: pendingIds,
                    prunedIds: finalPrunedIds,
                    upgradedKinds: finalUpgradedKinds,
                    snapshotUpdatedAt: snapshotUpdatedAt
                )
                self.applyPromotedIdleItems(allItems: updatedAll, promotedCount: promotedCount)
            }
        }
    }

    private func handleIdleCheckTick() {
        guard !isDismissing else { return }

        if !options.forceShow && !isT3Running() {
            terminateImmediately(clearQueue: true)
            return
        }

        reloadPrefsFromDiskIfChanged()

        var allItems = Store.withLock { Store.loadQueueUnlocked() }
        if allItems.isEmpty {
            stopIdleCheckTimer()
            if panel?.isVisible != true {
                terminateImmediately(clearQueue: false)
            }
            return
        }

        var pendingIdle = Store.idlePendingItems(from: allItems)
        if pendingIdle.isEmpty && !hasDeferredMaturedReminders {
            stopIdleCheckTimer()
            return
        }

        if !isIdleNotifyEnabled {
            if !pendingIdle.isEmpty {
                let remaining = removeIdlePendingItems(ids: Set(pendingIdle.map(\.id)))
                if remaining.isEmpty && panel?.isVisible != true {
                    terminateImmediately(clearQueue: false)
                    return
                }
            }
            stopIdleCheckTimer()
            return
        }

        let now = Date().timeIntervalSince1970
        let idleNow = currentSystemIdleSeconds()
        let threshold = effectiveIdleThresholdSeconds
        let lastActivity = now - idleNow
        let t3Frontmost = options.forceShow ? false : isT3Frontmost()

        // If the user remains continuously active well past the event without going idle,
        // expire stale .ready alerts so old threads don't resurface much later. Brief
        // nudges or finishing work in another thread within the active window stay queued,
        // and blocked alerts (.approval/.input/.secret) are never cancelled by activity.
        if !pendingIdle.isEmpty && idleNow < threshold {
            var cancelledIds = Set<String>()
            for item in pendingIdle {
                if shouldCancelIdlePendingItem(
                    item,
                    lastActivity: lastActivity,
                    idleNow: idleNow,
                    threshold: threshold
                ) {
                    cancelledIds.insert(item.id)
                }
            }
            if !cancelledIds.isEmpty {
                allItems = removeIdlePendingItems(ids: cancelledIds)
                if allItems.isEmpty && panel?.isVisible != true {
                    terminateImmediately(clearQueue: false)
                    return
                }
                pendingIdle = Store.idlePendingItems(from: allItems)
                if pendingIdle.isEmpty && !hasDeferredMaturedReminders {
                    stopIdleCheckTimer()
                    return
                }
            }
        }

        if idleNow >= threshold {
            if hasDeferredMaturedReminders && !isVerifyingSnoozeFire {
                hasDeferredMaturedReminders = false
                handleSnoozeFired()
            }
            if !pendingIdle.isEmpty && !isVerifyingIdlePromotion {
                verifyAndPromoteIdlePendingItems(pendingIdle)
            }
        } else if !t3Frontmost && !pendingIdle.isEmpty {
            // T3 Code is no longer frontmost while idle < threshold:
            // if user just interacted (e.g. switched apps), drop idle-pending .ready items
            // while keeping blocked approval/input/secret alerts intact.
            if idleNow < 5.0 {
                let droppableReadyIds = Set(pendingIdle.filter { $0.kind == .ready }.map(\.id))
                if !droppableReadyIds.isEmpty {
                    let remaining = removeIdlePendingItems(ids: droppableReadyIds)
                    if remaining.isEmpty && panel?.isVisible != true {
                        terminateImmediately(clearQueue: false)
                        return
                    }
                    if Store.idlePendingItems(from: remaining).isEmpty && !hasDeferredMaturedReminders {
                        stopIdleCheckTimer()
                    }
                }
            }
        }
    }

    private func hidePanelAndKeepSnoozing(allItems: [QueueItem]) {
        stopClockTimer()
        currentItems = []
        isReminder = false
        expandedThreadId = nil

        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)

        guard let panel, panel.isVisible else {
            isHidingForSnooze = false
            return
        }
        guard !isHidingForSnooze else { return }
        hideGeneration &+= 1
        let gen = hideGeneration
        isHidingForSnooze = true

        fadeOutPanel { [weak self] in
            guard let self, !self.isDismissing, self.isHidingForSnooze, self.hideGeneration == gen else {
                return
            }
            self.isHidingForSnooze = false
            self.panel?.orderOut(nil)
        }
    }

    private func dismissVisibleItems() {
        guard !isDismissing else { return }
        for item in currentItems {
            draftsByThreadId.removeValue(forKey: item.id)
            errorByThreadId.removeValue(forKey: item.id)
        }
        let remaining = Store.clearActiveAndIdlePendingKeepingSnoozed()
        if remaining.isEmpty {
            fadeOutAndExit(clearQueue: false)
        } else {
            hidePanelAndKeepSnoozing(allItems: remaining)
        }
    }

    private func scheduleSnooze(minutes: Int) {
        guard !isDismissing else { return }
        let delay = TimeInterval(minutes * options.snoozeScaleSeconds)
        let fireAt = Date().timeIntervalSince1970 + delay
        let allItems = Store.snoozeActiveItems(until: fireAt)
        if allItems.isEmpty {
            fadeOutAndExit(clearQueue: false)
        } else {
            hidePanelAndKeepSnoozing(allItems: allItems)
        }
    }

    private func promoteMaturedReminders(
        maturedIds: Set<String>,
        prunedIds: Set<String>,
        upgradedKinds: [String: AlertKind],
        snapshotUpdatedAt: [String: TimeInterval]
    ) -> [QueueItem] {
        let now = Date().timeIntervalSince1970
        return Store.withLock {
            var current = Store.loadQueueUnlocked()
            current.removeAll { item in
                guard prunedIds.contains(item.id) else { return false }
                let snapTime = snapshotUpdatedAt[item.id] ?? .infinity
                return item.updatedAt <= snapTime + 0.001
            }
            for idx in current.indices {
                let id = current[idx].id
                guard maturedIds.contains(id) else { continue }
                let snapTime = snapshotUpdatedAt[id] ?? .infinity
                guard current[idx].updatedAt <= snapTime + 0.001 else { continue }
                if let until = current[idx].snoozeUntil, until <= now + Self.snoozeMaturityTolerance {
                    current[idx].snoozeUntil = nil
                    current[idx].isReminded = true
                    if let newKind = upgradedKinds[id] {
                        current[idx].kind = newKind
                    }
                }
            }
            Store.saveQueueUnlocked(current)
            return Store.sortItems(current)
        }
    }

    private func pruneMaturedOnly(
        prunedIds: Set<String>,
        upgradedKinds: [String: AlertKind],
        snapshotUpdatedAt: [String: TimeInterval]
    ) -> [QueueItem] {
        return Store.withLock {
            var current = Store.loadQueueUnlocked()
            current.removeAll { item in
                guard prunedIds.contains(item.id) else { return false }
                let snapTime = snapshotUpdatedAt[item.id] ?? .infinity
                return item.updatedAt <= snapTime + 0.001
            }
            for idx in current.indices {
                let id = current[idx].id
                if let newKind = upgradedKinds[id],
                   current[idx].updatedAt <= (snapshotUpdatedAt[id] ?? .infinity) + 0.001 {
                    current[idx].kind = newKind
                }
            }
            Store.saveQueueUnlocked(current)
            return Store.sortItems(current)
        }
    }

    private func applyPromotedReminders(allItems: [QueueItem], playSoundIfVisible: Bool) {
        if allItems.isEmpty {
            fadeOutAndExit(clearQueue: false)
            return
        }
        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)

        let activeItems = Store.activeItems(from: allItems)
        if activeItems.isEmpty {
            if panel?.isVisible == true {
                hidePanelAndKeepSnoozing(allItems: allItems)
            } else {
                currentItems = []
            }
            return
        }

        let panelActivelyVisible = (panel?.isVisible == true && !isHidingForSnooze)
        hideGeneration &+= 1
        isHidingForSnooze = false

        let allReminded = activeItems.allSatisfy { $0.isReminded == true }
        presentOrUpdatePanel(
            items: activeItems,
            isReminder: allReminded,
            animateEntrance: !panelActivelyVisible,
            anchorTop: panelActivelyVisible
        )
        if panelActivelyVisible && playSoundIfVisible {
            playNotificationSound()
        }
        enrichQueueInBackground(pruneRunningIfOlderThan: 0)
    }

    private func handleSnoozeFired() {
        guard !isDismissing, !isVerifyingSnoozeFire else { return }
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeFireDate = nil

        if !options.forceShow && !isT3Running() {
            terminateImmediately(clearQueue: true)
            return
        }

        let now = Date().timeIntervalSince1970
        let allItems = Store.withLock { Store.loadQueueUnlocked() }
        if allItems.isEmpty {
            terminateImmediately(clearQueue: false)
            return
        }

        let matured = allItems.filter { item in
            guard let until = item.snoozeUntil else { return false }
            return until <= now + Self.snoozeMaturityTolerance
        }

        if matured.isEmpty {
            rescheduleNextSnoozeTimer(from: allItems)
            return
        }

        if !options.forceShow && isT3Frontmost() && !isIdleEligibleNow {
            hasDeferredMaturedReminders = true
            rescheduleNextSnoozeTimer(from: allItems)
            updateIdleMonitorState(from: allItems)
            return
        }

        hasDeferredMaturedReminders = false

        if options.forceShow {
            let updatedAll = promoteMaturedReminders(
                maturedIds: Set(matured.map(\.id)),
                prunedIds: [],
                upgradedKinds: [:],
                snapshotUpdatedAt: Dictionary(uniqueKeysWithValues: matured.map { ($0.id, $0.updatedAt) })
            )
            applyPromotedReminders(allItems: updatedAll, playSoundIfVisible: true)
            return
        }

        // Verify matured snoozed threads BEFORE showing/stacking them so resumed/settled threads never flash.
        snoozeVerifyGeneration &+= 1
        let verifyGen = snoozeVerifyGeneration
        isVerifyingSnoozeFire = true
        let cliPath = options.t3CLIPath
        let previouslyObservedPending = sawPendingRequestIds
        let maturedIds = Set(matured.map(\.id))
        let snapshotUpdatedAt = Dictionary(uniqueKeysWithValues: matured.map { ($0.id, $0.updatedAt) })

        Task.detached(priority: .userInitiated) {
            var prunedIds = Set<String>()
            var upgradedKinds: [String: AlertKind] = [:]
            var observedPendingIds = Set<String>()

            await withTaskGroup(of: (String, Bool, AlertKind?, Bool).self) { group in
                for item in matured {
                    let hadObservedPending = previouslyObservedPending.contains(item.id)
                    group.addTask {
                        guard let info = fetchT3ThreadInfo(threadId: item.id, cliPath: cliPath) else {
                            return (item.id, false, nil, false)
                        }
                        let pendingReqs = info.pendingRequestCount ?? 0
                        if isThreadSuppressed(info) {
                            return (item.id, true, nil, false)
                        }
                        if pendingReqs > 0 {
                            return (item.id, false, item.kind == .ready ? .approval : nil, true)
                        }
                        if isThreadActivelyGoing(info) {
                            let shouldPrune = (item.kind == .ready || item.kind == .approval || hadObservedPending)
                            return (item.id, shouldPrune, nil, false)
                        }
                        return (item.id, false, nil, false)
                    }
                }
                for await (id, prune, upgrade, sawPending) in group {
                    if prune { prunedIds.insert(id) }
                    if let upgrade { upgradedKinds[id] = upgrade }
                    if sawPending { observedPendingIds.insert(id) }
                }
            }

            let finalObservedPendingIds = observedPendingIds
            let finalPrunedIds = prunedIds
            let finalUpgradedKinds = upgradedKinds

            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                if self.snoozeVerifyGeneration == verifyGen {
                    self.isVerifyingSnoozeFire = false
                }
                self.sawPendingRequestIds.formUnion(finalObservedPendingIds)
                self.sawPendingRequestIds.subtract(finalPrunedIds)

                if !self.isT3Running() {
                    self.terminateImmediately(clearQueue: true)
                    return
                }

                if self.isT3Frontmost() && !self.isIdleEligibleNow {
                    let remaining = self.pruneMaturedOnly(
                        prunedIds: finalPrunedIds,
                        upgradedKinds: finalUpgradedKinds,
                        snapshotUpdatedAt: snapshotUpdatedAt
                    )
                    if remaining.isEmpty {
                        self.terminateImmediately(clearQueue: false)
                        return
                    }
                    if Store.snoozedItems(from: remaining).contains(where: { ($0.snoozeUntil ?? .infinity) <= Date().timeIntervalSince1970 + Self.snoozeMaturityTolerance }) {
                        self.hasDeferredMaturedReminders = true
                    }
                    self.rescheduleNextSnoozeTimer(from: remaining)
                    self.updateIdleMonitorState(from: remaining)
                    return
                }

                let updatedAll = self.promoteMaturedReminders(
                    maturedIds: maturedIds,
                    prunedIds: finalPrunedIds,
                    upgradedKinds: finalUpgradedKinds,
                    snapshotUpdatedAt: snapshotUpdatedAt
                )
                self.applyPromotedReminders(allItems: updatedAll, playSoundIfVisible: true)
            }
        }
    }

    private func focusT3CodeAndDismissVisible() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: kT3BundleId).first {
            app.unhide()
            app.activate(options: [.activateAllWindows])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-b", kT3BundleId]
        try? proc.run()

        dismissVisibleItems()
    }

    private func fadeOutPanel(completion: @escaping @MainActor () -> Void) {
        guard let panel, panel.isVisible else {
            completion()
            return
        }
        let targetOrigin = NSPoint(x: panel.frame.origin.x, y: panel.frame.origin.y + 6)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
            panel.animator().setFrameOrigin(targetOrigin)
        }, completionHandler: {
            Task { @MainActor in
                completion()
            }
        })
    }

    private func fadeOutAndExit(clearQueue: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        hideGeneration &+= 1
        snoozeVerifyGeneration &+= 1
        idleVerifyGeneration &+= 1
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeFireDate = nil
        hasDeferredMaturedReminders = false
        stopIdleCheckTimer()
        isHidingForSnooze = false
        isVerifyingSnoozeFire = false
        isVerifyingIdlePromotion = false
        stopClockTimer()
        if clearQueue {
            Store.clearAllItems()
        }
        Store.releaseDaemonClaim()

        fadeOutPanel { [weak self] in
            self?.terminateImmediately(clearQueue: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.terminateImmediately(clearQueue: false)
        }
    }

    private func terminateImmediately(clearQueue: Bool) {
        hideGeneration &+= 1
        snoozeVerifyGeneration &+= 1
        idleVerifyGeneration &+= 1
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeFireDate = nil
        hasDeferredMaturedReminders = false
        stopIdleCheckTimer()
        isHidingForSnooze = false
        isVerifyingSnoozeFire = false
        isVerifyingIdlePromotion = false
        stopClockTimer()
        panel?.orderOut(nil)
        if clearQueue {
            Store.clearAllItems()
        }
        Store.releaseDaemonClaim()
        Darwin.exit(0)
    }

    private func isT3Running() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: kT3BundleId).isEmpty
    }

    private func isT3Frontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kT3BundleId
    }

    @objc private func handleAppActivated(_ note: Notification) {
        guard !options.forceShow else { return }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == kT3BundleId {
            if isPresentingSettingsAlert || Date().timeIntervalSince1970 < suppressT3ActivationUntil {
                return
            }
            dismissVisibleItems()
        } else {
            if app.processIdentifier != getpid() && currentSystemIdleSeconds() < 5.0 {
                let pendingReady = Store.withLock {
                    Store.idlePendingItems(from: Store.loadQueueUnlocked()).filter { $0.kind == .ready }
                }
                if !pendingReady.isEmpty {
                    let remaining = removeIdlePendingItems(ids: Set(pendingReady.map(\.id)))
                    if remaining.isEmpty && panel?.isVisible != true {
                        terminateImmediately(clearQueue: false)
                        return
                    }
                    updateIdleMonitorState(from: remaining)
                }
            }
            if hasDeferredMaturedReminders {
                hasDeferredMaturedReminders = false
                syncBackgroundTimerActivity()
                handleSnoozeFired()
            }
        }
    }

    @objc private func handleAppTerminated(_ note: Notification) {
        guard !options.forceShow else { return }
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == kT3BundleId {
            terminateImmediately(clearQueue: true)
        }
    }

    @objc private func handleSystemWake(_ note: Notification) {
        guard !isDismissing else { return }
        let allItems = Store.withLock { Store.loadQueueUnlocked() }
        if allItems.isEmpty {
            terminateImmediately(clearQueue: false)
            return
        }
        rescheduleNextSnoozeTimer(from: allItems)
        updateIdleMonitorState(from: allItems)
    }
}

// MARK: - Main Entry Point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = AgentNotifyController(options: cliOptions)
    app.delegate = controller
    app.run()
}
