import AppKit
import Darwin
import Foundation
import SwiftUI

private typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Data Models (Schema v4, Strictly Invariant-Enforced)

struct UsageItem: Codable, Identifiable, Sendable, Equatable {
    let windowKind: String? // "current" | "weekly"
    let label: String
    let percent: Int
    let valueKind: String // "remaining" | "used"
    let resetText: String
    let resetAtMs: Double?

    var canonicalKind: String {
        if windowKind == "weekly" || windowKind == "current" { return windowKind! }
        let lower = label.lowercased()
        return (label.contains("周") || lower.contains("week")) ? "weekly" : "current"
    }

    var id: String {
        "\(canonicalKind)-\(percent)-\(valueKind)-\(Int(resetAtMs ?? 0))"
    }

    var normalizedLabel: String {
        canonicalKind == "weekly" ? "每周用量" : "当前用量"
    }

    var remainingPercent: Int {
        let clamped = min(100, max(0, percent))
        return valueKind == "remaining" ? clamped : (100 - clamped)
    }

    var usedPercent: Int {
        100 - remainingPercent
    }

    func displayPercent(metricMode: String) -> Int {
        metricMode == "used" ? usedPercent : remainingPercent
    }

    func isExpired(at nowMs: Double) -> Bool {
        guard let resetAtMs, resetAtMs > 0 else { return false }
        return nowMs >= resetAtMs
    }
}

struct UsageSnapshot: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let status: String // "empty" | "ok" | "stale_error" | "error"
    let updatedAtMs: Double
    let lastAttemptAtMs: Double
    let cooldownUntilMs: Double
    let backoffUntilMs: Double
    let accountPath: String
    let planTier: String?
    let items: [UsageItem]
    let summaryLines: [String]
    let errorCode: String?
    let errorText: String?
    let source: String

    static let empty = UsageSnapshot(
        schemaVersion: 4,
        status: "empty",
        updatedAtMs: 0,
        lastAttemptAtMs: 0,
        cooldownUntilMs: 0,
        backoffUntilMs: 0,
        accountPath: "/usage",
        planTier: nil,
        items: [],
        summaryLines: [],
        errorCode: nil,
        errorText: nil,
        source: "none"
    )

    var hasData: Bool {
        !items.isEmpty || !summaryLines.isEmpty
    }

    func tightestItem(at nowMs: Double) -> UsageItem? {
        guard !items.isEmpty else { return nil }
        let active = items.filter { !$0.isExpired(at: nowMs) }
        let pool = active.isEmpty ? items : active
        return pool.min(by: { $0.remainingPercent < $1.remainingPercent })
    }

    func anyExpired(at nowMs: Double) -> Bool {
        items.contains { $0.isExpired(at: nowMs) }
    }

    func earliestFutureResetMs(after nowMs: Double) -> Double? {
        items.compactMap(\.resetAtMs).filter { $0 > nowMs }.min()
    }

    private static func hasMultiDayResetMarker(_ text: String) -> Bool {
        let pattern = #"(\d{1,2}\s*月\s*\d{1,2}|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\b|(?:周|星期)[日天一二三四五六]|\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b|\d+\s*(?:天|d(?:ays?)?))"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Mathematical invariant enforcement mirrored from parser.js:
    /// - Collapses exact duplicate bars
    /// - Guarantees unique windowKind in {"current", "weekly"} and items.count <= 2
    /// - Arbitrates same-kind collisions by resetAtMs
    /// - Corrects legacy short-cycle (<6h) single-bar snapshots mislabeled as weekly
    /// - Strips summaryLines whenever structured items exist
    func sanitized(nowMs: Double = Date().timeIntervalSince1970 * 1000) -> UsageSnapshot {
        var dedup: [UsageItem] = []
        var seenExact = Set<String>()

        for raw in items {
            let pct = min(100, max(0, raw.percent))
            let vk = raw.valueKind == "remaining" ? "remaining" : "used"
            let exactKey = "\(pct)|\(vk)|\(raw.resetText)|\(Int((raw.resetAtMs ?? 0) / 60_000))"
            guard seenExact.insert(exactKey).inserted else { continue }
            let kind = raw.canonicalKind
            dedup.append(UsageItem(
                windowKind: kind,
                label: kind == "weekly" ? "每周用量" : "当前用量",
                percent: pct,
                valueKind: vk,
                resetText: raw.resetText,
                resetAtMs: raw.resetAtMs
            ))
        }

        var resolved: [UsageItem] = []
        if dedup.count >= 2 {
            var a = dedup[0]
            var b = dedup[1]
            if a.canonicalKind == b.canonicalKind {
                let aMs = a.resetAtMs ?? Double.greatestFiniteMagnitude
                let bMs = b.resetAtMs ?? Double.greatestFiniteMagnitude
                let aIsCurrent = aMs <= bMs
                a = UsageItem(
                    windowKind: aIsCurrent ? "current" : "weekly",
                    label: aIsCurrent ? "当前用量" : "每周用量",
                    percent: a.percent,
                    valueKind: a.valueKind,
                    resetText: a.resetText,
                    resetAtMs: a.resetAtMs
                )
                b = UsageItem(
                    windowKind: aIsCurrent ? "weekly" : "current",
                    label: aIsCurrent ? "每周用量" : "当前用量",
                    percent: b.percent,
                    valueKind: b.valueKind,
                    resetText: b.resetText,
                    resetAtMs: b.resetAtMs
                )
            }
            resolved = [a, b].sorted { $0.canonicalKind < $1.canonicalKind } // "current" < "weekly"
        } else if let only = dedup.first {
            // Repair legacy v3 snapshot where a short-cycle (<6h) single item was mislabeled weekly
            var kind = only.canonicalKind
            if schemaVersion < 4,
               kind == "weekly",
               let resetAt = only.resetAtMs,
               (resetAt - updatedAtMs) <= 6 * 3600_000,
               !Self.hasMultiDayResetMarker(only.resetText) {
                kind = "current"
            }
            resolved = [UsageItem(
                windowKind: kind,
                label: kind == "weekly" ? "每周用量" : "当前用量",
                percent: only.percent,
                valueKind: only.valueKind,
                resetText: only.resetText,
                resetAtMs: only.resetAtMs
            )]
        }

        let safeSummary = resolved.isEmpty ? Array(summaryLines.prefix(4)) : []
        return UsageSnapshot(
            schemaVersion: schemaVersion,
            status: status,
            updatedAtMs: updatedAtMs,
            lastAttemptAtMs: lastAttemptAtMs,
            cooldownUntilMs: cooldownUntilMs,
            backoffUntilMs: backoffUntilMs,
            accountPath: accountPath,
            planTier: planTier,
            items: resolved,
            summaryLines: safeSummary,
            errorCode: errorCode,
            errorText: errorText,
            source: source
        )
    }
}

struct SharedConfig: Codable, Sendable, Equatable {
    var schemaVersion: Int = 4
    var targetURL: String = "https://gemini.google.com/usage"
    var metricMode: String = "remaining" // "remaining" | "used"
    var menuBarStyle: String = "sparkle_percent" // "sparkle_percent" | "sparkle_only"
    var cooldownSec: Int = 60
    var autoRefreshMinutes: Int = 10 // 0 = manual only, 1...1440 = minutes

    static let `default` = SharedConfig()

    static func normalizeAutoRefreshMinutes(_ raw: Int) -> Int {
        if raw == 0 { return 0 }
        if (1...1440).contains(raw) { return raw }
        return 10
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case targetURL
        case metricMode
        case menuBarStyle
        case cooldownSec
        case autoRefreshMinutes
    }

    init(
        schemaVersion: Int = 4,
        targetURL: String = "https://gemini.google.com/usage",
        metricMode: String = "remaining",
        menuBarStyle: String = "sparkle_percent",
        cooldownSec: Int = 60,
        autoRefreshMinutes: Int = 10
    ) {
        self.schemaVersion = schemaVersion
        self.targetURL = targetURL
        self.metricMode = (metricMode == "used") ? "used" : "remaining"
        self.menuBarStyle = (menuBarStyle == "sparkle_only") ? "sparkle_only" : "sparkle_percent"
        self.cooldownSec = min(300, max(30, cooldownSec))
        self.autoRefreshMinutes = Self.normalizeAutoRefreshMinutes(autoRefreshMinutes)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 4
        self.targetURL = try container.decodeIfPresent(String.self, forKey: .targetURL)
            ?? "https://gemini.google.com/usage"
        let decodedMetric = try container.decodeIfPresent(String.self, forKey: .metricMode) ?? "remaining"
        self.metricMode = (decodedMetric == "used") ? "used" : "remaining"
        let decodedStyle = try container.decodeIfPresent(String.self, forKey: .menuBarStyle) ?? "sparkle_percent"
        self.menuBarStyle = (decodedStyle == "sparkle_only") ? "sparkle_only" : "sparkle_percent"
        let decodedCooldown = try container.decodeIfPresent(Int.self, forKey: .cooldownSec) ?? 60
        self.cooldownSec = min(300, max(30, decodedCooldown))
        if let decodedAuto = try container.decodeIfPresent(Int.self, forKey: .autoRefreshMinutes) {
            self.autoRefreshMinutes = Self.normalizeAutoRefreshMinutes(decodedAuto)
        } else {
            self.autoRefreshMinutes = 10
        }
    }
}

struct BridgeState: Codable, Sendable {
    let connected: Bool
    let pid: Int32
    let updatedAtMs: Double
    let socketPath: String
}

struct TargetURLPreset: Sendable {
    let title: String
    let url: String
}

// MARK: - Paths & Shared Config Store (~/.gemini-usage/config.json)

enum BridgePaths {
    static var stateDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini-usage", isDirectory: true)
    }

    static var hostsDir: URL {
        stateDir.appendingPathComponent("hosts", isDirectory: true)
    }

    static var snapshotURL: URL {
        stateDir.appendingPathComponent("snapshot.json")
    }

    static var configURL: URL {
        stateDir.appendingPathComponent("config.json")
    }

    static var extensionDirURL: URL {
        let fm = FileManager.default
        let sibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("chrome-bridge", isDirectory: true)
        if fm.fileExists(atPath: sibling.appendingPathComponent("manifest.json").path) {
            return sibling
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("chrome-bridge", isDirectory: true),
           fm.fileExists(atPath: bundled.appendingPathComponent("manifest.json").path) {
            return bundled
        }
        let synced = stateDir.appendingPathComponent("chrome-bridge", isDirectory: true)
        if fm.fileExists(atPath: synced.appendingPathComponent("manifest.json").path) {
            return synced
        }
        return stateDir
    }

    static func ensureSecureStateDirs() {
        let fm = FileManager.default
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(at: hostsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDir.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hostsDir.path)
    }

    static func liveHostSockets() -> [String] {
        let fm = FileManager.default
        let allowedPrefix = stateDir.standardizedFileURL.path + "/"
        let myUid = Darwin.getuid()
        let nowMs = Date().timeIntervalSince1970 * 1000

        guard let names = try? fm.contentsOfDirectory(atPath: hostsDir.path) else {
            return []
        }

        var live: [(updatedAtMs: Double, socketPath: String)] = []
        for name in names where name.hasPrefix("host-") && name.hasSuffix(".json") {
            let url = hostsDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(BridgeState.self, from: data),
                  state.connected,
                  state.pid > 0,
                  Darwin.kill(state.pid, 0) == 0 else {
                continue
            }
            // Reject stale heartbeats (> 2 min) to guard against PID reuse
            if state.updatedAtMs > 0 && (nowMs - state.updatedAtMs) > 120_000 {
                continue
            }
            let resolvedSock = URL(fileURLWithPath: state.socketPath).standardizedFileURL.path
            guard resolvedSock.hasPrefix(allowedPrefix) else { continue }

            var st = stat()
            guard Darwin.lstat(resolvedSock, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFSOCK,
                  st.st_uid == myUid else {
                continue
            }
            live.append((state.updatedAtMs, resolvedSock))
        }
        return live.sorted { $0.updatedAtMs > $1.updatedAtMs }.map(\.socketPath)
    }
}

@MainActor
final class SharedConfigStore {
    static let shared = SharedConfigStore()

    static let urlPresets: [TargetURLPreset] = [
        TargetURLPreset(title: "默认账号（自动）", url: "https://gemini.google.com/usage"),
        TargetURLPreset(title: "账号 0", url: "https://gemini.google.com/u/0/usage?pli=1"),
        TargetURLPreset(title: "账号 1", url: "https://gemini.google.com/u/1/usage?pli=1"),
        TargetURLPreset(title: "账号 2", url: "https://gemini.google.com/u/2/usage?pli=1"),
        TargetURLPreset(title: "账号 3", url: "https://gemini.google.com/u/3/usage?pli=1"),
    ]

    static func validateUsageURL(_ raw: String) -> URL? {
        guard let comps = URLComponents(string: raw),
              comps.scheme == "https",
              comps.host == "gemini.google.com",
              comps.port == nil,
              comps.user == nil,
              comps.password == nil else {
            return nil
        }
        let path = comps.path
        let isValid = (path == "/usage")
            || (path.range(of: #"^/u/\d+/usage$"#, options: .regularExpression) != nil)
        return isValid ? comps.url : nil
    }

    static func decodeAndValidate(from data: Data) -> SharedConfig? {
        guard var decoded = try? JSONDecoder().decode(SharedConfig.self, from: data) else {
            return nil
        }
        if validateUsageURL(decoded.targetURL) == nil {
            decoded.targetURL = SharedConfig.default.targetURL
        }
        if decoded.metricMode != "used" && decoded.metricMode != "remaining" {
            decoded.metricMode = "remaining"
        }
        if decoded.menuBarStyle != "sparkle_only" && decoded.menuBarStyle != "sparkle_percent" {
            decoded.menuBarStyle = "sparkle_percent"
        }
        decoded.autoRefreshMinutes = SharedConfig.normalizeAutoRefreshMinutes(decoded.autoRefreshMinutes)
        return decoded
    }

    func load() -> SharedConfig {
        guard let data = try? Data(contentsOf: BridgePaths.configURL),
              let decoded = Self.decodeAndValidate(from: data) else {
            return .default
        }
        return decoded
    }

    func save(_ config: SharedConfig) {
        let fm = FileManager.default
        BridgePaths.ensureSecureStateDirs()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        let tmp = BridgePaths.stateDir.appendingPathComponent("config.\(ProcessInfo.processInfo.processIdentifier).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try fm.replaceItemAt(BridgePaths.configURL, withItemAt: tmp)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: BridgePaths.configURL.path)
        } catch {
            try? data.write(to: BridgePaths.configURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: BridgePaths.configURL.path)
            try? fm.removeItem(at: tmp)
        }
    }
}

// MARK: - LaunchAgent & Safe One-Click Install to /Applications

enum LaunchAtLoginHelper {
    static let label = "com.esmeralda.gemini-usage-menubar"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var configuredExecutablePath: String? {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = plist["ProgramArguments"] as? [String] else {
            return nil
        }
        return args.first
    }

    static var isInStandardApplicationsFolder: Bool {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .standardizedFileURL.path
        return bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(userApps + "/")
    }

    static var isEnabled: Bool {
        guard let saved = configuredExecutablePath,
              let current = Bundle.main.executablePath else { return false }
        return saved == current && FileManager.default.isExecutableFile(atPath: saved)
    }

    static func repairPathIfMoved() {
        guard FileManager.default.fileExists(atPath: plistURL.path),
              isInStandardApplicationsFolder,
              let execPath = Bundle.main.executablePath,
              configuredExecutablePath != execPath else { return }
        try? writeLaunchAgent(executablePath: execPath)
    }

    static func writeLaunchAgent(executablePath: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    static func setEnabled(_ enable: Bool) throws {
        let fm = FileManager.default
        if !enable {
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
            }
            return
        }
        guard let execPath = Bundle.main.executablePath, !execPath.isEmpty else {
            throw NSError(domain: label, code: 1, userInfo: [NSLocalizedDescriptionKey: "无法定位应用路径。"])
        }
        try writeLaunchAgent(executablePath: execPath)
    }

    static func installToApplicationsAndEnableLogin() throws -> URL {
        let fm = FileManager.default
        let sourceBundle = Bundle.main.bundleURL.standardizedFileURL
        let bundleName = sourceBundle.lastPathComponent
        let execName = Bundle.main.executableURL?.lastPathComponent ?? "GeminiUsageMenuBar"

        let candidates: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]

        var chosenDir: URL?
        for dir in candidates {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if fm.isWritableFile(atPath: dir.path) {
                chosenDir = dir
                break
            }
        }
        guard let destDir = chosenDir else {
            throw NSError(domain: label, code: 3, userInfo: [NSLocalizedDescriptionKey: "应用程序目录不可写，请手动拖拽安装。"])
        }

        let destBundle = destDir.appendingPathComponent(bundleName, isDirectory: true)
        if destBundle.standardizedFileURL != sourceBundle {
            let staging = destDir.appendingPathComponent(".\(bundleName).staging-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: sourceBundle, to: staging)
            if fm.fileExists(atPath: destBundle.path) {
                _ = try fm.replaceItemAt(destBundle, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destBundle)
            }
        }

        let destExec = destBundle.appendingPathComponent("Contents/MacOS/\(execName)").path
        try writeLaunchAgent(executablePath: destExec)
        return destBundle
    }
}

// MARK: - Hardened Unix Domain Socket Client (SO_NOSIGPIPE + 256KB Cap + UID/Path Verification)

enum UnixSocketClient {
    enum SocketError: Error, Equatable {
        case notAvailable
        case invalidPath
        case connectFailed
        case ioFailed
        case responseTooLarge
    }

    static let maxResponseBytes = 256 * 1024

    static func sendLine(
        _ line: String,
        socketPath: String,
        allowedPrefix: String? = nil,
        timeoutSec: Int = 12
    ) -> Result<String, SocketError> {
        let resolvedSock = URL(fileURLWithPath: socketPath).standardizedFileURL.path
        let prefix = allowedPrefix ?? (BridgePaths.stateDir.standardizedFileURL.path + "/")
        guard resolvedSock.hasPrefix(prefix) else { return .failure(.invalidPath) }

        var st = stat()
        guard Darwin.lstat(resolvedSock, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFSOCK,
              st.st_uid == Darwin.getuid() else {
            return .failure(.notAvailable)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.ioFailed) }
        defer { Darwin.close(fd) }

        // Prevent SIGPIPE from killing the menu bar process if bridge-host exits mid-send
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = resolvedSock.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return .failure(.invalidPath) }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connResult == 0 else { return .failure(.connectFailed) }

        // Complete write loop handling partial writes and EINTR
        let payload = Array((line + "\n").utf8)
        var totalSent = 0
        while totalSent < payload.count {
            let n = payload.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: totalSent), payload.count - totalSent, 0)
            }
            if n > 0 {
                totalSent += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return .failure(.ioFailed)
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                if responseData.count + n > maxResponseBytes {
                    return .failure(.responseTooLarge)
                }
                responseData.append(contentsOf: buf[0..<n])
                if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }

        let text = String(data: responseData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .success(text)
    }
}

// MARK: - Countdown & Time Formatting (Cached Formatter, Exact Hour/Min)

@MainActor
enum TimeFormatterHelper {
    private static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    static func shortClock(from resetAtMs: Double, nowMs: Double) -> String {
        let target = Date(timeIntervalSince1970: resetAtMs / 1000.0)
        let now = Date(timeIntervalSince1970: nowMs / 1000.0)
        let cal = Calendar.current
        let clockStr = hhmmFormatter.string(from: target)

        if cal.isDate(target, inSameDayAs: now) {
            return clockStr
        }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
           cal.isDate(target, inSameDayAs: tomorrow) {
            return "明天 \(clockStr)"
        }
        let weekday = cal.component(.weekday, from: target)
        let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let wStr = (weekday >= 1 && weekday < names.count) ? names[weekday] : ""
        return "\(wStr) \(clockStr)"
    }

    static func countdownText(item: UsageItem, nowMs: Double, isRefreshing: Bool) -> String {
        guard let resetAtMs = item.resetAtMs, resetAtMs > 0 else {
            return item.resetText
        }
        let diffSec = Int((resetAtMs - nowMs) / 1000.0)
        let clock = shortClock(from: resetAtMs, nowMs: nowMs)

        if diffSec <= 0 {
            return isRefreshing
                ? "已过 \(clock) 重置时刻 · 正在确认新周期"
                : "已过 \(clock) 重置时刻 · 点击刷新确认"
        }

        let days = diffSec / 86400
        let hours = (diffSec % 86400) / 3600
        let mins = (diffSec % 3600) / 60

        if days > 0 {
            return hours > 0 ? "\(days) 天 \(hours) 小时后重置 · \(clock)" : "\(days) 天后重置 · \(clock)"
        }
        if hours > 0 {
            return mins > 0 ? "\(hours) 小时 \(mins) 分后重置 · \(clock)" : "\(hours) 小时后重置 · \(clock)"
        }
        return "\(max(1, mins)) 分钟后重置 · \(clock)"
    }
}

// MARK: - Reactive View Model (Zero-CPU Dual-Dir kqueue Watchers)

@MainActor
final class UsageViewModel: ObservableObject {
    static let blockerErrorCodes: Set<String> = [
        "auth_required",
        "no_browser_window",
        "redirected_away",
        "script_inject_failed",
        "invalid_url",
    ]

    @Published var snapshot: UsageSnapshot = .empty
    @Published var config: SharedConfig = .default
    @Published var bridgeConnected: Bool = false
    @Published var isRefreshing: Bool = false
    @Published var nowMs: Double = Date().timeIntervalSince1970 * 1000
    @Published var copiedExtensionsURL: Bool = false
    @Published var showingRulesSheet: Bool = false

    var onMenuBarNeedsUpdate: (() -> Void)?

    private var tickTimer: Timer?
    private var resetWatchTimer: Timer?
    nonisolated(unsafe) private var stateDirSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var hostsDirSource: DispatchSourceFileSystemObject?
    private let ioQueue = DispatchQueue(label: "com.esmeralda.gemini-usage-menubar.io", qos: .userInitiated)
    private let previewMode: Bool

    init(
        previewSnapshot: UsageSnapshot? = nil,
        previewConfig: SharedConfig? = nil,
        previewConnected: Bool = true,
        previewRefreshing: Bool = false,
        previewNowMs: Double? = nil
    ) {
        if let previewSnapshot {
            let initialNow = previewNowMs ?? (Date().timeIntervalSince1970 * 1000)
            self.previewMode = true
            self.snapshot = previewSnapshot.sanitized(nowMs: initialNow)
            self.config = previewConfig ?? .default
            self.bridgeConnected = previewConnected
            self.isRefreshing = previewRefreshing
            self.nowMs = initialNow
        } else {
            self.previewMode = false
            BridgePaths.ensureSecureStateDirs()
            self.config = SharedConfigStore.shared.load()
            reloadFromDisk()
            startDirectoryWatchers()
        }
    }

    deinit {
        stateDirSource?.cancel()
        hostsDirSource?.cancel()
    }

    var lockUntilMs: Double {
        max(snapshot.cooldownUntilMs, snapshot.backoffUntilMs)
    }

    var cooldownRemainingSec: Int {
        let diff = (lockUntilMs - nowMs) / 1000.0
        return diff > 0 ? Int(ceil(diff)) : 0
    }

    var isInErrorBackoff: Bool {
        snapshot.backoffUntilMs > nowMs && snapshot.errorCode != nil
    }

    var isErrorSnapshot: Bool {
        snapshot.status == "stale_error" || snapshot.status == "error"
    }

    var hasUserBlockerError: Bool {
        guard bridgeConnected, isErrorSnapshot, let code = snapshot.errorCode else {
            return false
        }
        return Self.blockerErrorCodes.contains(code)
    }

    var hasTransientError: Bool {
        guard bridgeConnected, isErrorSnapshot else { return false }
        return !hasUserBlockerError
    }

    var cooldownTotalSec: Double {
        if isInErrorBackoff {
            let inferred = (snapshot.backoffUntilMs - snapshot.lastAttemptAtMs) / 1000.0
            return max(60.0, inferred > 0 ? inferred : 180.0)
        }
        return Double(max(30, config.cooldownSec))
    }

    var cooldownProgress: Double {
        guard cooldownRemainingSec > 0 else { return 0 }
        let ratio = Double(cooldownRemainingSec) / cooldownTotalSec
        return min(1.0, max(0.05, ratio))
    }

    var cooldownTooltip: String {
        let secs = cooldownRemainingSec
        let mins = secs / 60
        let rem = secs % 60
        let span = mins > 0 ? "\(mins)分\(rem)秒" : "\(secs)秒"
        return hasUserBlockerError && isInErrorBackoff
            ? "保护退避中 · \(span)后可重试"
            : "冷却保护中 · \(span)后可再次刷新"
    }

    var refreshButtonTooltip: String {
        guard bridgeConnected else { return "Chrome 扩展未连接" }
        if config.autoRefreshMinutes == 0 {
            return "手动刷新（已设为仅手动）"
        }
        return "立即手动刷新（开窗自动刷新：每 \(config.autoRefreshMinutes) 分钟）"
    }

    /// Quiet, restrained callout policy:
    /// - NEVER shows a yellow warning box for transient timeouts/rate-limits/network blips.
    /// - Shows a compact single-line notice ONLY when user intervention is required.
    var inlineNoticeText: String? {
        guard !isRefreshing else { return nil }
        if !bridgeConnected {
            return snapshot.hasData ? "Chrome 静默桥未连接，当前保留上次记录" : nil
        }
        guard hasUserBlockerError else {
            return nil
        }
        switch snapshot.errorCode {
        case "auth_required":
            return "尚未登录目标账号，请先打开原页确认"
        case "no_browser_window":
            return "请先打开任意 Chrome 窗口后再刷新"
        case "redirected_away":
            return "当前账号跳转至非用量页，请切换账号"
        case "script_inject_failed":
            return "扩展未能读取页面，请检查后重试"
        case "invalid_url":
            return "目标用量网址无效，请在设置中重选账号"
        default:
            return nil
        }
    }

    /// Calm secondary hint when there is zero historical data yet and a transient timeout occurs.
    var emptyTransientHintText: String? {
        guard !isRefreshing, bridgeConnected, !snapshot.hasData, hasTransientError else {
            return nil
        }
        return "暂未同步到额度，可点右上角重试或查看原页"
    }

    /// Age phrase for normal synced snapshots (< 45s -> "刚刚", >= 45s -> at least "1 分钟前").
    private var syncAgePhrase: String {
        guard snapshot.updatedAtMs > 0 else { return "" }
        let sec = max(0, Int((nowMs - snapshot.updatedAtMs) / 1000.0))
        if sec < 45 { return "刚刚" }
        if sec < 3600 { return "\(max(1, sec / 60)) 分钟前" }
        if sec < 86400 { return "\(sec / 3600) 小时前" }
        return "\(sec / 86400) 天前"
    }

    /// Age phrase for unupdated snapshots (< 60s -> "刚刚", >= 60s -> "X 分钟前").
    private var transientAgePhrase: String {
        guard snapshot.updatedAtMs > 0 else { return "" }
        let sec = max(0, Int((nowMs - snapshot.updatedAtMs) / 1000.0))
        if sec < 60 { return "刚刚" }
        if sec < 3600 { return "\(sec / 60) 分钟前" }
        if sec < 86400 { return "\(sec / 3600) 小时前" }
        return "\(sec / 86400) 天前"
    }

    var normalSyncedFooterText: String {
        guard snapshot.updatedAtMs > 0 else { return "尚未同步" }
        let sec = max(0, Int((nowMs - snapshot.updatedAtMs) / 1000.0))
        if sec < 45 { return "刚刚同步" }
        return "\(syncAgePhrase)同步"
    }

    var unupdatedFooterText: String {
        guard snapshot.updatedAtMs > 0 else { return "保留上次记录 · 本次未更新" }
        return "\(transientAgePhrase) · 本次未更新"
    }

    var relativeUpdatedText: String {
        guard snapshot.updatedAtMs > 0 else { return "尚未同步" }
        if hasTransientError || hasUserBlockerError {
            return "\(transientAgePhrase) · 本次未更新"
        }
        return normalSyncedFooterText
    }

    var footerStatusText: String {
        if isRefreshing {
            return "正在静默同步…"
        }
        if !bridgeConnected {
            return snapshot.hasData ? "Chrome 未连接" : "等待 Chrome 扩展连通"
        }
        if hasTransientError {
            return snapshot.hasData ? unupdatedFooterText : "暂未同步"
        }
        if hasUserBlockerError {
            return snapshot.hasData ? unupdatedFooterText : "同步未完成"
        }
        if snapshot.hasData {
            return snapshot.updatedAtMs > 0 ? normalSyncedFooterText : "保留上次记录"
        }
        return normalSyncedFooterText
    }

    private var transientFailureBrief: String {
        switch snapshot.errorCode {
        case "parse_timeout", "spa_loading_timeout", "timeout":
            return "刚才尝试同步超时"
        case "upstream_error", "rate_limited":
            return "刚才页面暂时限流"
        case "network_error":
            return "刚才网络连接波动"
        case "extension_error", "tab_closed":
            return "刚才后台标签页同步中断"
        default:
            return "刚才尝试同步未完成"
        }
    }

    var footerTooltipText: String {
        if isRefreshing {
            return "正在后台静默同步最新额度"
        }
        if !bridgeConnected {
            let syncedAt = snapshot.updatedAtMs > 0 ? "上次同步于 \(syncAgePhrase)" : "尚未同步额度快照"
            return snapshot.updatedAtMs > 0 ? "\(syncedAt) · Chrome 静默桥未连接" : "Chrome 静默桥未连接"
        }
        if let blocker = inlineNoticeText {
            let syncedAt = snapshot.updatedAtMs > 0 ? "上次成功同步于 \(transientAgePhrase)" : "尚未同步额度快照"
            return snapshot.updatedAtMs > 0 ? "\(syncedAt) · \(blocker)" : blocker
        }
        if hasTransientError {
            let retryHint = cooldownRemainingSec > 0 ? "冷却结束后点右上角可重试" : "点右上角可重试"
            if snapshot.updatedAtMs > 0 {
                return "上次成功同步于 \(transientAgePhrase) · \(transientFailureBrief)（\(retryHint)）"
            }
            return "\(transientFailureBrief)（\(retryHint)，或点右下角查看原页）"
        }
        guard snapshot.updatedAtMs > 0 else {
            return "尚未同步额度快照 · 点右上角可立即同步（点击可查看同步规则）"
        }
        let autoMin = config.autoRefreshMinutes
        if autoMin == 0 {
            return "上次同步于 \(syncAgePhrase) · 已设为仅手动刷新（点右上角可随时手刷）"
        }
        let elapsedMs = nowMs - snapshot.updatedAtMs
        let intervalMs = Double(autoMin) * 60_000.0
        if elapsedMs < intervalMs {
            return "正常缓存中 · 满 \(autoMin) 分钟后点开将自动刷新（点右上角可随时手刷）"
        }
        return "上次同步于 \(syncAgePhrase) · 已满 \(autoMin) 分钟自动刷新间隔（点右上角可随时手刷）"
    }

    var statusDotColor: Color {
        if isRefreshing { return Color.accentColor }
        if !bridgeConnected { return Color.secondary.opacity(0.50) }
        if hasUserBlockerError { return Color.orange.opacity(0.88) }
        if hasTransientError || snapshot.anyExpired(at: nowMs) { return Color.secondary.opacity(0.58) }
        return Color.green
    }

    var autoRefreshRuleValueText: String {
        config.autoRefreshMinutes == 0 ? "仅手动刷新" : "每 \(config.autoRefreshMinutes) 分钟"
    }

    func requestShowRulesSheet() {
        showingRulesSheet = true
    }

    func notifyPopoverDidClose() {
        showingRulesSheet = false
    }

    /// Pure decision rule separating popover-open auto refresh (`manual: false`) from user click (`manual: true`).
    func shouldTriggerRefresh(manual: Bool) -> Bool {
        guard bridgeConnected else { return false }
        guard !isRefreshing else { return false }
        guard cooldownRemainingSec == 0 else { return false }

        if manual {
            return true
        }

        guard config.autoRefreshMinutes > 0 else {
            return false
        }
        if !snapshot.hasData {
            return true
        }
        if snapshot.anyExpired(at: nowMs) {
            return true
        }
        if snapshot.updatedAtMs <= 0 {
            return true
        }
        let elapsedMs = nowMs - snapshot.updatedAtMs
        let intervalMs = Double(config.autoRefreshMinutes) * 60_000.0
        return elapsedMs >= intervalMs
    }

    private func watchDirectory(_ url: URL) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            self?.nowMs = Date().timeIntervalSince1970 * 1000
            self?.reloadFromDisk()
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        src.resume()
        return src
    }

    private func startDirectoryWatchers() {
        BridgePaths.ensureSecureStateDirs()
        stateDirSource = watchDirectory(BridgePaths.stateDir)
        hostsDirSource = watchDirectory(BridgePaths.hostsDir)
    }

    private func scheduleNextResetTimer() {
        resetWatchTimer?.invalidate()
        resetWatchTimer = nil
        guard !previewMode else { return }
        guard let nextReset = snapshot.earliestFutureResetMs(after: nowMs) else { return }
        let delay = max(1.0, (nextReset - nowMs) / 1000.0 + 0.5)
        resetWatchTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.nowMs = Date().timeIntervalSince1970 * 1000
                self.onMenuBarNeedsUpdate?()
                self.scheduleNextResetTimer()
            }
        }
    }

    /// 1s timer updates countdown labels in memory ONLY—no repeated disk I/O (kqueue handles file updates).
    func startTicking() {
        guard !previewMode else { return }
        stopTicking()
        nowMs = Date().timeIntervalSince1970 * 1000
        reloadFromDisk()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.nowMs = Date().timeIntervalSince1970 * 1000
            }
        }
    }

    func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    func reloadFromDisk() {
        guard !previewMode else { return }
        var changed = false

        let loadedCfg = SharedConfigStore.shared.load()
        if loadedCfg != config {
            config = loadedCfg
            changed = true
        }

        if FileManager.default.fileExists(atPath: BridgePaths.snapshotURL.path) {
            if let data = try? Data(contentsOf: BridgePaths.snapshotURL),
               let decoded = try? JSONDecoder().decode(UsageSnapshot.self, from: data) {
                let clean = decoded.sanitized(nowMs: nowMs)
                if clean != snapshot {
                    snapshot = clean
                    changed = true
                }
            }
        } else if snapshot != .empty {
            snapshot = .empty
            changed = true
        }

        let connected = !BridgePaths.liveHostSockets().isEmpty
        if connected != bridgeConnected {
            bridgeConnected = connected
            changed = true
        }

        if changed {
            scheduleNextResetTimer()
            onMenuBarNeedsUpdate?()
        }
    }

    func toggleMetricMode() {
        var next = config
        next.metricMode = (next.metricMode == "used") ? "remaining" : "used"
        config = next
        if !previewMode {
            SharedConfigStore.shared.save(next)
        }
        onMenuBarNeedsUpdate?()
    }

    func toggleMenuBarStyle() {
        var next = config
        next.menuBarStyle = (next.menuBarStyle == "sparkle_only") ? "sparkle_percent" : "sparkle_only"
        config = next
        if !previewMode {
            SharedConfigStore.shared.save(next)
        }
        onMenuBarNeedsUpdate?()
    }

    func setAutoRefreshMinutes(_ minutes: Int) {
        var next = config
        next.autoRefreshMinutes = SharedConfig.normalizeAutoRefreshMinutes(minutes)
        config = next
        if !previewMode {
            SharedConfigStore.shared.save(next)
        }
        onMenuBarNeedsUpdate?()
    }

    func setTargetURL(_ url: String) {
        guard SharedConfigStore.validateUsageURL(url) != nil else { return }
        let didChange = (url != config.targetURL)
        var next = config
        next.targetURL = url
        config = next
        if !previewMode {
            SharedConfigStore.shared.save(next)
            if didChange {
                requestRefreshIfAllowed(manual: true)
            }
        }
    }

    func requestRefreshIfAllowed(manual: Bool = false) {
        guard !previewMode else { return }
        reloadFromDisk()
        nowMs = Date().timeIntervalSince1970 * 1000

        let sockets = BridgePaths.liveHostSockets()
        bridgeConnected = !sockets.isEmpty
        guard shouldTriggerRefresh(manual: manual) else { return }

        isRefreshing = true
        onMenuBarNeedsUpdate?()
        let targetURL = config.targetURL

        let payloadDict: [String: String] = ["cmd": "refresh", "url": targetURL]
        let payloadLine: String
        if let d = try? JSONSerialization.data(withJSONObject: payloadDict),
           let s = String(data: d, encoding: .utf8) {
            payloadLine = s
        } else {
            isRefreshing = false
            onMenuBarNeedsUpdate?()
            return
        }

        ioQueue.async { [weak self] in
            for sockPath in sockets {
                let res = UnixSocketClient.sendLine(payloadLine, socketPath: sockPath, timeoutSec: 20)
                switch res {
                case .success(let reply) where !reply.isEmpty:
                    break
                case .failure(.connectFailed), .failure(.notAvailable):
                    continue // try next live host socket only on connect failure
                default:
                    break // abort immediately on timeout / io error to avoid N x 12s hang
                }
                break
            }
            let vm = self
            Task { @MainActor in
                guard let vm else { return }
                vm.isRefreshing = false
                vm.nowMs = Date().timeIntervalSince1970 * 1000
                vm.reloadFromDisk()
                vm.onMenuBarNeedsUpdate?()
            }
        }
    }

    func openExtensionFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([BridgePaths.extensionDirURL])
    }

    func copyChromeExtensionsURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("chrome://extensions", forType: .string)
        copiedExtensionsURL = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedExtensionsURL = false
        }
    }

    func openUsagePageInBrowser() {
        if let url = SharedConfigStore.validateUsageURL(config.targetURL) {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Apple-Native Frosted-Glass SwiftUI Card (v4.3 · 300pt)

struct GeminiSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let cx = w * 0.46
        let cy = h * 0.52
        let r = min(w, h) * 0.42
        let c = r * 0.24

        var p = Path()
        p.move(to: CGPoint(x: cx, y: cy - r))
        p.addCurve(to: CGPoint(x: cx + r, y: cy), control1: CGPoint(x: cx + c, y: cy - c), control2: CGPoint(x: cx + c, y: cy - c))
        p.addCurve(to: CGPoint(x: cx, y: cy + r), control1: CGPoint(x: cx + c, y: cy + c), control2: CGPoint(x: cx + c, y: cy + c))
        p.addCurve(to: CGPoint(x: cx - r, y: cy), control1: CGPoint(x: cx - c, y: cy + c), control2: CGPoint(x: cx - c, y: cy + c))
        p.addCurve(to: CGPoint(x: cx, y: cy - r), control1: CGPoint(x: cx - c, y: cy - c), control2: CGPoint(x: cx - c, y: cy - c))
        p.closeSubpath()

        let sx = w * 0.80
        let sy = h * 0.22
        let sr = min(w, h) * 0.16
        let sc = sr * 0.24
        p.move(to: CGPoint(x: sx, y: sy - sr))
        p.addCurve(to: CGPoint(x: sx + sr, y: sy), control1: CGPoint(x: sx + sc, y: sy - sc), control2: CGPoint(x: sx + sc, y: sy - sc))
        p.addCurve(to: CGPoint(x: sx, y: sy + sr), control1: CGPoint(x: sx + sc, y: sy + sc), control2: CGPoint(x: sx + sc, y: sy + sc))
        p.addCurve(to: CGPoint(x: sx - sr, y: sy), control1: CGPoint(x: sx - sc, y: sy + sc), control2: CGPoint(x: sx - sc, y: sy + sc))
        p.addCurve(to: CGPoint(x: sx, y: sy - sr), control1: CGPoint(x: sx - sc, y: sy - sc), control2: CGPoint(x: sx - sc, y: sy - sc))
        p.closeSubpath()
        return p
    }
}

struct HoverIconButton: View {
    let systemName: String
    let tooltip: String
    var disabled: Bool = false
    let action: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(disabled ? .tertiary : (hovered ? .primary : .secondary))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered && !disabled ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

/// Quiet Apple-native 24x24 radial cooldown ring — replaces noisy "42s" capsule pills.
struct CooldownRingIndicator: View {
    let progress: Double
    let isUrgentBackoff: Bool
    let tooltip: String

    @ViewState private var hovered = false

    private var ringColor: Color {
        isUrgentBackoff ? Color.orange.opacity(0.75) : Color.accentColor.opacity(0.62)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.05) : Color.clear)

            Circle()
                .stroke(Color.primary.opacity(0.11), lineWidth: 1.5)
                .frame(width: 17, height: 17)

            Circle()
                .trim(from: 0, to: CGFloat(progress))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 17, height: 17)
                .animation(.linear(duration: 0.95), value: progress)

            Image(systemName: "arrow.clockwise")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(isUrgentBackoff ? Color.orange.opacity(0.72) : Color.secondary.opacity(0.45))
        }
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct HoverFooterLink: View {
    let title: String
    let tooltip: String
    let action: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 2.5) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.trailing, -6)
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct HoverBackButton: View {
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("返回")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.leading, -7)
        .help("返回额度主视图")
        .onHover { hovered = $0 }
    }
}

struct HoverMenuTextButton: View {
    let title: String
    let tooltip: String
    let onOpenMenu: (NSView) -> Void

    @ViewState private var hovered = false
    @ViewState private var anchorView: NSView?

    var body: some View {
        Button {
            if let anchorView {
                onOpenMenu(anchorView)
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .padding(.leading, -6)
        .background(AnchorViewResolver(anchorView: $anchorView))
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct ShimmerOverlay: View {
    @ViewState private var phase: CGFloat = -0.6

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, Color.white.opacity(0.28), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: geo.size.width * 0.45)
            .offset(x: phase * geo.size.width)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: false)) {
                    phase = 1.25
                }
            }
        }
        .clipped()
    }
}

struct QuotaMeterRow: View {
    let item: UsageItem
    let metricMode: String
    let nowMs: Double
    let isRefreshing: Bool
    var isPrimary: Bool = true
    let onToggleMetric: () -> Void

    @ViewState private var metricHovered = false

    private var expired: Bool { item.isExpired(at: nowMs) }
    private var remaining: Int { item.remainingPercent }
    private var displayedPercent: Int { item.displayPercent(metricMode: metricMode) }
    private var prefixText: String { metricMode == "used" ? "已用" : "剩余" }

    private var barGradient: LinearGradient {
        if expired {
            return LinearGradient(
                colors: [Color.primary.opacity(0.20), Color.primary.opacity(0.14)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        if remaining <= 15 {
            return LinearGradient(
                colors: [Color(red: 0.96, green: 0.41, blue: 0.37), Color(red: 0.89, green: 0.27, blue: 0.27)],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else if remaining <= 35 {
            return LinearGradient(
                colors: [Color(red: 0.96, green: 0.72, blue: 0.28), Color(red: 0.91, green: 0.56, blue: 0.16)],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            return LinearGradient(
                colors: [Color(red: 0.36, green: 0.70, blue: 1.0), Color(red: 0.22, green: 0.51, blue: 0.97)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isPrimary ? 7 : 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.normalizedLabel)
                    .font(.system(size: isPrimary ? 13 : 12, weight: .medium))
                    .foregroundStyle(isPrimary ? Color.primary.opacity(0.88) : Color.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button(action: onToggleMetric) {
                    HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                        if expired {
                            Text("待刷新")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(.tertiary)
                            Text("—%")
                                .font(.system(size: isPrimary ? 19 : 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text(prefixText)
                                .font(.system(size: isPrimary ? 11 : 10.5, weight: .regular))
                                .foregroundStyle(.secondary.opacity(0.82))
                            Text("\(displayedPercent)%")
                                .font(.system(size: isPrimary ? 19.5 : 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(isPrimary ? Color.primary : Color.primary.opacity(0.90))
                                .contentTransition(.numericText())
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(metricHovered ? Color.primary.opacity(0.07) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .padding(.trailing, -6)
                .help("点击切换「剩余 / 已用」显示口径")
                .onHover { metricHovered = $0 }
            }

            GeometryReader { geo in
                let fillFraction = expired ? 0.0 : CGFloat(displayedPercent) / 100.0
                let width = max(0, geo.size.width * fillFraction)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.095))
                    if !expired {
                        Capsule(style: .continuous)
                            .fill(barGradient)
                            .frame(width: displayedPercent > 0 ? max(isPrimary ? 6 : 5, width) : 0)
                            .animation(.spring(response: 0.38, dampingFraction: 0.92), value: displayedPercent)
                    }
                    if isRefreshing {
                        ShimmerOverlay()
                            .clipShape(Capsule(style: .continuous))
                    }
                }
            }
            .frame(height: isPrimary ? 6 : 4.5)

            let subtitle = TimeFormatterHelper.countdownText(item: item, nowMs: nowMs, isRefreshing: isRefreshing)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(expired ? Color.orange.opacity(0.88) : Color.secondary.opacity(0.76))
                    .lineLimit(1)
            }
        }
    }
}

struct InlineNoticeCallout: View {
    let text: String
    let isOffline: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: isOffline ? "bolt.slash.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isOffline ? Color.secondary : Color.orange.opacity(0.90))

            Text(text)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.84))
                .lineLimit(1)
                .minimumScaleFactor(0.92)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isOffline ? Color.primary.opacity(0.05) : Color.orange.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isOffline ? Color.primary.opacity(0.09) : Color.orange.opacity(0.20), lineWidth: 0.5)
        )
    }
}

private struct RuleRhythmRow: View {
    let label: String
    let badgeText: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                Spacer(minLength: 6)
                Text(badgeText)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.92))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                    )
            }
            Text(detail)
                .font(.system(size: 10.8, weight: .regular))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RuleStatusLegendRow: View {
    let dotColor: Color
    let leadText: String
    let detailText: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 5.5, height: 5.5)
                .padding(.top, 4.5)

            (Text(leadText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color.primary.opacity(0.88))
             + Text(detailText)
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(.secondary))
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PopoverContentView: View {
    @ObservedObject var viewModel: UsageViewModel
    let onOpenSettingsMenu: (NSView) -> Void
    let onOpenAutoRefreshMenu: (NSView) -> Void
    let forcedShowingRules: Bool?

    @ViewState private var statusHovered = false

    init(
        viewModel: UsageViewModel,
        initialShowingRules: Bool = false,
        onOpenSettingsMenu: @escaping (NSView) -> Void,
        onOpenAutoRefreshMenu: @escaping (NSView) -> Void = { _ in }
    ) {
        self.viewModel = viewModel
        self.forcedShowingRules = initialShowingRules ? true : nil
        self.onOpenSettingsMenu = onOpenSettingsMenu
        self.onOpenAutoRefreshMenu = onOpenAutoRefreshMenu
    }

    private var isShowingRules: Bool {
        forcedShowingRules ?? viewModel.showingRulesSheet
    }

    var body: some View {
        VStack(spacing: 0) {
            if isShowingRules {
                rulesHeaderSection
                insetHairline
                rulesBodySection
                insetHairline
                rulesFooterSection
            } else {
                headerSection
                insetHairline
                bodySection
                insetHairline
                footerSection
            }
        }
        .frame(width: 300)
        .background(Color.clear)
        .animation(.easeInOut(duration: 0.18), value: isShowingRules)
    }

    private var insetHairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 0.5)
            .padding(.horizontal, 16)
    }

    private var softSectionDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.06))
            .frame(height: 0.5)
    }

    private var headerSection: some View {
        HStack(spacing: 6) {
            GeminiSparkleShape()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.42, green: 0.76, blue: 1.0), Color(red: 0.25, green: 0.53, blue: 0.98)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 14, height: 14)
                .opacity(viewModel.isRefreshing ? 0.65 : 1.0)

            Text("Gemini 额度")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()

            if let tier = viewModel.snapshot.planTier, !tier.isEmpty {
                Text(tier)
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.55)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                    )
                    .fixedSize()
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                if viewModel.isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.68)
                        .frame(width: 24, height: 24)
                } else if viewModel.cooldownRemainingSec > 0 && viewModel.bridgeConnected {
                    CooldownRingIndicator(
                        progress: viewModel.cooldownProgress,
                        isUrgentBackoff: viewModel.hasUserBlockerError && viewModel.isInErrorBackoff,
                        tooltip: viewModel.cooldownTooltip
                    )
                } else {
                    HoverIconButton(
                        systemName: "arrow.clockwise",
                        tooltip: viewModel.refreshButtonTooltip,
                        disabled: !viewModel.bridgeConnected
                    ) {
                        viewModel.requestRefreshIfAllowed(manual: true)
                    }
                }

                SettingsAnchorButton(onOpenMenu: onOpenSettingsMenu)
                    .frame(width: 24, height: 24)
            }
            .padding(.trailing, -4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 10)
    }

    private var rulesHeaderSection: some View {
        ZStack {
            HStack {
                HoverBackButton {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        viewModel.showingRulesSheet = false
                    }
                }
                Spacer(minLength: 8)
            }

            Text("同步规则")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    private var rulesBodySection: some View {
        VStack(alignment: .leading, spacing: 10.5) {
            VStack(alignment: .leading, spacing: 7) {
                Text("当前刷新节奏")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                RuleRhythmRow(
                    label: "开窗自动刷新",
                    badgeText: viewModel.autoRefreshRuleValueText,
                    detail: "未满间隔点开秒看缓存，不触发浏览器读取"
                )

                RuleRhythmRow(
                    label: "手动刷新保护",
                    badgeText: "\(viewModel.config.cooldownSec) 秒冷却",
                    detail: "防手抖重复触发；刚过重置时刻点开自动确认"
                )

                RuleRhythmRow(
                    label: "后台定时轮询",
                    badgeText: "已关闭",
                    detail: "仅在你主动打开或点击时读取，零后台耗电"
                )
            }

            softSectionDivider

            VStack(alignment: .leading, spacing: 5.5) {
                Text("为什么不能高频实时读取")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                Text("Google 暂未向个人版 Gemini 网页与桌面端开放实时额度查询接口，本工具仅借用你当前已登录浏览器静默读取用量页。")
                    .font(.system(size: 10.8, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)

                Text("短时间频繁重载会触发 Google 官方页面的安全限流（「出了点问题」），因此默认开启 \(viewModel.config.cooldownSec) 秒冷却与 3 分钟限流退避。")
                    .font(.system(size: 10.8, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)
            }

            softSectionDivider

            VStack(alignment: .leading, spacing: 5.5) {
                Text("状态标识说明")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                RuleStatusLegendRow(
                    dotColor: Color.green,
                    leadText: "绿点：",
                    detailText: "已按规则正常同步（缓存有效）"
                )

                RuleStatusLegendRow(
                    dotColor: Color.secondary.opacity(0.58),
                    leadText: "灰点「本次未更新」：",
                    detailText: "刚才读取未完成，已保留上次清晰记录，不弹打扰框"
                )

                RuleStatusLegendRow(
                    dotColor: Color.orange.opacity(0.88),
                    leadText: "橙点：",
                    detailText: "需你操作（如登录账号或打开 Chrome 窗口）"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var rulesFooterSection: some View {
        HStack(spacing: 6) {
            HoverMenuTextButton(
                title: "调整刷新间隔…",
                tooltip: "修改开窗自动刷新间隔",
                onOpenMenu: onOpenAutoRefreshMenu
            )

            Spacer(minLength: 8)

            HoverFooterLink(title: "原页", tooltip: "在浏览器中打开官方用量页") {
                viewModel.openUsagePageInBrowser()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var bodySection: some View {
        if !viewModel.snapshot.items.isEmpty {
            VStack(spacing: 14) {
                ForEach(Array(viewModel.snapshot.items.enumerated()), id: \.element.id) { idx, item in
                    QuotaMeterRow(
                        item: item,
                        metricMode: viewModel.config.metricMode,
                        nowMs: viewModel.nowMs,
                        isRefreshing: viewModel.isRefreshing,
                        isPrimary: idx == 0,
                        onToggleMetric: {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.90)) {
                                viewModel.toggleMetricMode()
                            }
                        }
                    )
                }

                if let notice = viewModel.inlineNoticeText {
                    InlineNoticeCallout(
                        text: notice,
                        isOffline: !viewModel.bridgeConnected
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
        } else if !viewModel.snapshot.summaryLines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(viewModel.snapshot.summaryLines.enumerated()), id: \.offset) { idx, line in
                    Text(line)
                        .font(.system(size: idx == 0 ? 13 : 11.5, weight: idx == 0 ? .medium : .regular))
                        .foregroundStyle(idx == 0 ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        } else if viewModel.bridgeConnected {
            VStack(spacing: 12) {
                if viewModel.isRefreshing {
                    ForEach(0..<2, id: \.self) { idx in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.09)).frame(width: 56, height: 11)
                                Spacer()
                                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.09)).frame(width: idx == 0 ? 58 : 48, height: idx == 0 ? 16 : 13)
                            }
                            Capsule().fill(Color.primary.opacity(0.10)).frame(height: idx == 0 ? 6 : 4.5).overlay(ShimmerOverlay().clipShape(Capsule()))
                            RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.07)).frame(width: 118, height: 10)
                        }
                    }
                } else if let notice = viewModel.inlineNoticeText {
                    InlineNoticeCallout(text: notice, isOffline: false)
                } else if let calmHint = viewModel.emptyTransientHintText {
                    Text(calmHint)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("点击右上角刷新按钮同步一次最新额度")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("连接 Chrome 静默桥")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("仅需一次：打开 Chrome 扩展页，开启「开发者模式」并拖入扩展目录即自动连通。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2.5)

                HStack(spacing: 8) {
                    Button {
                        viewModel.openExtensionFolder()
                    } label: {
                        Text("打开扩展目录")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        viewModel.copyChromeExtensionsURL()
                    } label: {
                        Text(viewModel.copiedExtensionsURL ? "已复制 ✓" : "复制扩展页地址")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
        }
    }

    private var footerSection: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    viewModel.showingRulesSheet = true
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.statusDotColor)
                        .frame(width: 5.5, height: 5.5)

                    Text(viewModel.footerStatusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusHovered ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(statusHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .padding(.leading, -5)
            .help(viewModel.footerTooltipText)
            .onHover { statusHovered = $0 }

            Spacer(minLength: 8)

            HoverFooterLink(title: "原页", tooltip: "在浏览器中打开官方用量页") {
                viewModel.openUsagePageInBrowser()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

/// Interactive settings button with identical 24x24 rounded hover pill to HoverIconButton.
struct SettingsAnchorButton: View {
    let onOpenMenu: (NSView) -> Void
    @ViewState private var hovered = false
    @ViewState private var anchorView: NSView?

    var body: some View {
        Button {
            if let anchorView {
                onOpenMenu(anchorView)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .background(AnchorViewResolver(anchorView: $anchorView))
        .help("更多选项")
        .onHover { hovered = $0 }
    }
}

private struct AnchorViewResolver: NSViewRepresentable {
    @Binding var anchorView: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let view { anchorView = view }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if anchorView !== nsView {
            DispatchQueue.main.async { [weak nsView] in
                if let nsView { anchorView = nsView }
            }
        }
    }
}

// MARK: - Menu Bar Icon + Glanceable Percentage Renderer

enum MenuBarIconFactory {
    @MainActor
    static func makeSparkleIcon(tint: NSColor? = nil) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let isTemplate = (tint == nil)
        let image = NSImage(size: size, flipped: false) { _ in
            (tint ?? NSColor.labelColor).setFill()

            let cx: CGFloat = 7.4
            let cy: CGFloat = 7.6
            let outerR: CGFloat = 6.2
            let ctrl: CGFloat = 1.45

            let mainPath = NSBezierPath()
            mainPath.move(to: NSPoint(x: cx, y: cy + outerR))
            mainPath.curve(to: NSPoint(x: cx + outerR, y: cy), controlPoint1: NSPoint(x: cx + ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy + ctrl))
            mainPath.curve(to: NSPoint(x: cx, y: cy - outerR), controlPoint1: NSPoint(x: cx + ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy - ctrl))
            mainPath.curve(to: NSPoint(x: cx - outerR, y: cy), controlPoint1: NSPoint(x: cx - ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy - ctrl))
            mainPath.curve(to: NSPoint(x: cx, y: cy + outerR), controlPoint1: NSPoint(x: cx - ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy + ctrl))
            mainPath.close()
            mainPath.fill()

            let sx: CGFloat = 12.8
            let sy: CGFloat = 12.8
            let sr: CGFloat = 2.3
            let sc: CGFloat = 0.55

            let smallPath = NSBezierPath()
            smallPath.move(to: NSPoint(x: sx, y: sy + sr))
            smallPath.curve(to: NSPoint(x: sx + sr, y: sy), controlPoint1: NSPoint(x: sx + sc, y: sy + sc), controlPoint2: NSPoint(x: sx + sc, y: sy + sc))
            smallPath.curve(to: NSPoint(x: sx, y: sy - sr), controlPoint1: NSPoint(x: sx + sc, y: sy - sc), controlPoint2: NSPoint(x: sx + sc, y: sy - sc))
            smallPath.curve(to: NSPoint(x: sx - sr, y: sy), controlPoint1: NSPoint(x: sx - sc, y: sy - sc), controlPoint2: NSPoint(x: sx - sc, y: sy - sc))
            smallPath.curve(to: NSPoint(x: sx, y: sy + sr), controlPoint1: NSPoint(x: sx - sc, y: sy + sc), controlPoint2: NSPoint(x: sx - sc, y: sy + sc))
            smallPath.close()
            smallPath.fill()
            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    @MainActor
    static func makePercentTitle(_ numberText: String, suffix: String, color: NSColor?) -> NSAttributedString {
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        let sufFont = NSFont.systemFont(ofSize: 10.0, weight: .medium)
        let result = NSMutableAttributedString()

        var numAttrs: [NSAttributedString.Key: Any] = [.font: numFont]
        var sufAttrs: [NSAttributedString.Key: Any] = [.font: sufFont, .baselineOffset: 0.3]
        if let color {
            numAttrs[.foregroundColor] = color
            sufAttrs[.foregroundColor] = color
        }

        result.append(NSAttributedString(string: " \(numberText)", attributes: numAttrs))
        if !suffix.isEmpty {
            result.append(NSAttributedString(string: suffix, attributes: sufAttrs))
        }
        return result
    }
}

// MARK: - App Delegate (Pure Native Transient NSPopover, Zero Hotkey)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let viewModel = UsageViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        LaunchAtLoginHelper.repairPathIfMoved()
        installHiddenEditMenu()

        let hosting = NSHostingController(
            rootView: PopoverContentView(
                viewModel: viewModel,
                onOpenSettingsMenu: { [weak self] anchorView in
                    self?.showSettingsMenu(anchorView: anchorView)
                },
                onOpenAutoRefreshMenu: { [weak self] anchorView in
                    self?.showAutoRefreshMenu(anchorView: anchorView)
                }
            )
        )
        hosting.sizingOptions = [.preferredContentSize]

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = hosting
        popover.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        viewModel.onMenuBarNeedsUpdate = { [weak self] in
            self?.refreshMenuBarAppearance()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        refreshMenuBarAppearance()
    }

    @objc private func handleSystemDidWake() {
        viewModel.nowMs = Date().timeIntervalSince1970 * 1000
        viewModel.reloadFromDisk()
        refreshMenuBarAppearance()
    }

    private func refreshMenuBarAppearance() {
        guard let button = statusItem.button else { return }
        let snap = viewModel.snapshot
        let cfg = viewModel.config
        let now = viewModel.nowMs
        let showPercent = (cfg.menuBarStyle == "sparkle_percent")

        let tightest = snap.tightestItem(at: now)
        let allExpired = !snap.items.isEmpty && snap.items.allSatisfy { $0.isExpired(at: now) }
        let anyExpired = snap.anyExpired(at: now)

        let semanticColor: NSColor? = {
            guard let tightest, !allExpired else { return nil }
            let rem = tightest.remainingPercent
            if rem <= 15 {
                return NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        ? NSColor(calibratedRed: 0.94, green: 0.39, blue: 0.37, alpha: 1.0)
                        : NSColor(calibratedRed: 0.79, green: 0.23, blue: 0.21, alpha: 1.0)
                }
            }
            if rem <= 35 {
                return NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        ? NSColor(calibratedRed: 0.94, green: 0.71, blue: 0.33, alpha: 1.0)
                        : NSColor(calibratedRed: 0.76, green: 0.47, blue: 0.06, alpha: 1.0)
                }
            }
            return nil
        }()

        button.image = MenuBarIconFactory.makeSparkleIcon(tint: semanticColor)

        if showPercent {
            if allExpired {
                button.attributedTitle = MenuBarIconFactory.makePercentTitle("···", suffix: "", color: nil)
            } else if let tightest {
                let pct = tightest.displayPercent(metricMode: cfg.metricMode)
                button.attributedTitle = MenuBarIconFactory.makePercentTitle("\(pct)", suffix: "%", color: semanticColor)
            } else {
                button.attributedTitle = NSAttributedString(string: "")
            }
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }

        if viewModel.isRefreshing {
            button.alphaValue = 0.62
        } else if !viewModel.bridgeConnected || allExpired {
            button.alphaValue = 0.48
        } else if anyExpired {
            button.alphaValue = 0.75
        } else {
            button.alphaValue = 1.0
        }

        let stateHint = viewModel.bridgeConnected ? viewModel.relativeUpdatedText : "Chrome 未连接"
        button.toolTip = "Gemini 用量（\(stateHint) · 左键查看 · 右键设置）"
    }

    private func installHiddenEditMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        let isRight = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
        if isRight {
            if popover.isShown { popover.performClose(nil) }
            showSettingsMenu(anchorView: sender)
        } else {
            togglePopover()
        }
    }

    private func openPopoverIfNeeded(triggerAutoRefresh: Bool) {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            viewModel.startTicking()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            if triggerAutoRefresh {
                viewModel.requestRefreshIfAllowed(manual: false)
            }
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        openPopoverIfNeeded(triggerAutoRefresh: true)
    }

    func popoverDidClose(_ notification: Notification) {
        viewModel.notifyPopoverDidClose()
        viewModel.stopTicking()
        refreshMenuBarAppearance()
    }

    // MARK: - Settings Menu (Minimal Human-Language Apple NSMenu)

    private func buildAutoRefreshSubmenu(currentMinutes: Int) -> NSMenu {
        let autoRefreshSubmenu = NSMenu()
        let autoPresets: [(minutes: Int, title: String)] = [
            (5, "5 分钟"),
            (10, "10 分钟（默认）"),
            (15, "15 分钟"),
            (30, "30 分钟"),
            (0, "仅手动刷新"),
        ]
        var matchedAutoPreset = false
        for preset in autoPresets {
            let item = NSMenuItem(title: preset.title, action: #selector(selectAutoRefreshPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.minutes
            if currentMinutes == preset.minutes {
                item.state = .on
                matchedAutoPreset = true
            }
            autoRefreshSubmenu.addItem(item)
        }
        autoRefreshSubmenu.addItem(.separator())
        let customAutoItem = NSMenuItem(
            title: matchedAutoPreset ? "自定义分钟…" : "自定义分钟（当前 \(currentMinutes) 分钟）…",
            action: #selector(editCustomAutoRefreshMinutes),
            keyEquivalent: ""
        )
        customAutoItem.target = self
        if !matchedAutoPreset {
            customAutoItem.state = .on
        }
        autoRefreshSubmenu.addItem(customAutoItem)
        return autoRefreshSubmenu
    }

    private func showAutoRefreshMenu(anchorView: NSView) {
        let menu = buildAutoRefreshSubmenu(currentMinutes: viewModel.config.autoRefreshMinutes)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
    }

    private func showSettingsMenu(anchorView: NSView) {
        let menu = NSMenu()
        let cfg = viewModel.config

        let barPctItem = NSMenuItem(title: "菜单栏显示百分比", action: #selector(toggleMenuBarPercent), keyEquivalent: "")
        barPctItem.target = self
        barPctItem.state = (cfg.menuBarStyle == "sparkle_percent") ? .on : .off
        menu.addItem(barPctItem)

        let metricMenuItem = NSMenuItem(title: "额度显示口径", action: nil, keyEquivalent: "")
        let metricSubmenu = NSMenu()
        let remainItem = NSMenuItem(title: "显示剩余额度", action: #selector(selectMetricRemaining), keyEquivalent: "")
        remainItem.target = self
        remainItem.state = (cfg.metricMode != "used") ? .on : .off
        let usedItem = NSMenuItem(title: "显示已用额度", action: #selector(selectMetricUsed), keyEquivalent: "")
        usedItem.target = self
        usedItem.state = (cfg.metricMode == "used") ? .on : .off
        metricSubmenu.addItem(remainItem)
        metricSubmenu.addItem(usedItem)
        metricMenuItem.submenu = metricSubmenu
        menu.addItem(metricMenuItem)

        let autoRefreshMenuItem = NSMenuItem(title: "开窗自动刷新", action: nil, keyEquivalent: "")
        autoRefreshMenuItem.submenu = buildAutoRefreshSubmenu(currentMinutes: cfg.autoRefreshMinutes)
        menu.addItem(autoRefreshMenuItem)

        let rulesItem = NSMenuItem(title: "同步规则与说明", action: #selector(openSyncRulesSheet), keyEquivalent: "")
        rulesItem.target = self
        menu.addItem(rulesItem)

        menu.addItem(.separator())

        let urlMenuItem = NSMenuItem(title: "切换浏览器账号", action: nil, keyEquivalent: "")
        let urlSubmenu = NSMenu()
        var matchedPreset = false
        for preset in SharedConfigStore.urlPresets {
            let item = NSMenuItem(title: preset.title, action: #selector(selectURLPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.url
            if preset.url == cfg.targetURL {
                item.state = .on
                matchedPreset = true
            }
            urlSubmenu.addItem(item)
        }
        urlSubmenu.addItem(.separator())
        let customItem = NSMenuItem(
            title: matchedPreset ? "自定义用量网址…" : "自定义用量网址（当前）…",
            action: #selector(editCustomURL),
            keyEquivalent: ""
        )
        customItem.target = self
        if !matchedPreset { customItem.state = .on }
        urlSubmenu.addItem(customItem)
        urlMenuItem.submenu = urlSubmenu
        menu.addItem(urlMenuItem)

        let openPageItem = NSMenuItem(title: "在浏览器打开用量页", action: #selector(openUsagePage), keyEquivalent: "")
        openPageItem.target = self
        menu.addItem(openPageItem)

        menu.addItem(.separator())

        if !LaunchAtLoginHelper.isInStandardApplicationsFolder {
            let installItem = NSMenuItem(title: "移入「应用程序」并开启自启", action: #selector(installAndEnableLogin), keyEquivalent: "")
            installItem.target = self
            menu.addItem(installItem)
        } else {
            let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = LaunchAtLoginHelper.isEnabled ? .on : .off
            menu.addItem(loginItem)
        }

        let extItem = NSMenuItem(title: "打开扩展目录", action: #selector(openExtensionFolder), keyEquivalent: "")
        extItem.target = self
        menu.addItem(extItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
    }

    @objc private func openSyncRulesSheet() {
        openPopoverIfNeeded(triggerAutoRefresh: false)
        viewModel.requestShowRulesSheet()
    }

    @objc private func toggleMenuBarPercent() {
        viewModel.toggleMenuBarStyle()
    }

    @objc private func selectMetricRemaining() {
        if viewModel.config.metricMode != "remaining" {
            viewModel.toggleMetricMode()
        }
    }

    @objc private func selectMetricUsed() {
        if viewModel.config.metricMode != "used" {
            viewModel.toggleMetricMode()
        }
    }

    @objc private func selectAutoRefreshPreset(_ sender: NSMenuItem) {
        viewModel.setAutoRefreshMinutes(sender.tag)
    }

    @objc private func editCustomAutoRefreshMinutes() {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "自定义开窗自动刷新间隔"
        alert.informativeText = "请输入 1 ~ 1440 之间的整数分钟（如需关闭自动刷新，可在菜单中选择「仅手动刷新」）："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = viewModel.config.autoRefreshMinutes > 0 ? "\(viewModel.config.autoRefreshMinutes)" : "10"
        field.placeholderString = "1 ~ 1440"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let minutes = Int(trimmed), (1...1440).contains(minutes) {
                viewModel.setAutoRefreshMinutes(minutes)
            } else {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = "分钟数格式不正确"
                err.informativeText = "请输入 1 到 1440 之间的整数分钟（例如 10 或 45）。"
                err.addButton(withTitle: "好")
                err.runModal()
            }
        } else if response == .alertSecondButtonReturn {
            viewModel.setAutoRefreshMinutes(SharedConfig.default.autoRefreshMinutes)
        }
    }

    @objc private func openUsagePage() {
        viewModel.openUsagePageInBrowser()
    }

    @objc private func selectURLPreset(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        viewModel.setTargetURL(url)
    }

    @objc private func openExtensionFolder() {
        viewModel.openExtensionFolder()
    }

    @objc private func editCustomURL() {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "自定义 Gemini 用量网址"
        alert.informativeText = "支持粘贴（⌘V）：例如 https://gemini.google.com/usage 或 https://gemini.google.com/u/0/usage"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = viewModel.config.targetURL
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if SharedConfigStore.validateUsageURL(trimmed) != nil {
                viewModel.setTargetURL(trimmed)
            } else {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = "网址格式不正确"
                err.informativeText = "请填写 https://gemini.google.com/usage 或 https://gemini.google.com/u/数字/usage 格式的地址。"
                err.addButton(withTitle: "好")
                err.runModal()
            }
        } else if response == .alertSecondButtonReturn {
            viewModel.setTargetURL(SharedConfig.default.targetURL)
        }
    }

    /// Eliminates dual-instance suicide race: spawns detached delayed launch, then exits immediately.
    @objc private func installAndEnableLogin() {
        if popover.isShown { popover.performClose(nil) }
        do {
            let destBundle = try LaunchAtLoginHelper.installToApplicationsAndEnableLogin()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "sleep 0.5 && exec /usr/bin/open -g \"$1\"", "_", destBundle.path]
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let err = NSAlert()
            err.alertStyle = .warning
            err.messageText = "安装到「应用程序」失败"
            err.informativeText = error.localizedDescription
            err.addButton(withTitle: "好")
            err.runModal()
        }
    }

    @objc private func toggleLaunchAtLogin() {
        try? LaunchAtLoginHelper.setEnabled(!LaunchAtLoginHelper.isEnabled)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Built-In Swift Self-Test (--self-test)

@MainActor
func runSwiftSelfTests() {
    let now = Date().timeIntervalSince1970 * 1000

    // Test 1: Duplicate identical weekly rows MUST collapse to 1 unique row
    let dupSnap = UsageSnapshot(
        schemaVersion: 3, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
        items: [
            UsageItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
            UsageItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
        ],
        summaryLines: ["发起新对话", "私密标题"], errorCode: nil, errorText: nil, source: "silent_tab"
    ).sanitized(nowMs: now)

    precondition(dupSnap.items.count == 1, "Expected duplicate rows to collapse to 1")
    precondition(dupSnap.items[0].canonicalKind == "current", "Expected legacy <6h weekly row to repair to current")
    precondition(dupSnap.summaryLines.isEmpty, "Expected summaryLines stripped when items exist")

    // Test 2: Two distinct rows both mislabeled weekly MUST arbitrate to [current, weekly] with unique IDs
    let conflictSnap = UsageSnapshot(
        schemaVersion: 4, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
        items: [
            UsageItem(windowKind: "weekly", label: "每周用量", percent: 20, valueKind: "used", resetText: "周一 06:00 重置", resetAtMs: now + 4 * 86400_000),
            UsageItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
        ],
        summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
    ).sanitized(nowMs: now)

    precondition(conflictSnap.items.count == 2, "Expected 2 arbitrated rows")
    precondition(conflictSnap.items[0].canonicalKind == "current" && conflictSnap.items[0].percent == 3, "Shorter reset must be current")
    precondition(conflictSnap.items[1].canonicalKind == "weekly" && conflictSnap.items[1].percent == 20, "Longer reset must be weekly")
    precondition(Set(conflictSnap.items.map(\.id)).count == 2, "ForEach IDs must be strictly unique")

    // Test 3: Exact hour countdown must NOT show "2 小时 1 分" when mins == 0
    let exactTwoHours = UsageItem(windowKind: "current", label: "当前用量", percent: 10, valueKind: "used", resetText: "", resetAtMs: now + 7205_000)
    let cdText = TimeFormatterHelper.countdownText(item: exactTwoHours, nowMs: now, isRefreshing: false)
    precondition(cdText.hasPrefix("2 小时后重置"), "Unexpected countdown formatting: \(cdText)")

    // Test 4: UnixSocketClient rejects paths outside allowed prefix
    let badPathRes = UnixSocketClient.sendLine("{}", socketPath: "/tmp/evil.sock")
    precondition(badPathRes == .failure(.invalidPath), "Expected invalidPath rejection")

    // Test 5: Legacy config.json without autoRefreshMinutes defaults to 10 AND preserves sparkle_only / metricMode / targetURL
    let legacyJSON = """
    {
      "schemaVersion": 4,
      "targetURL": "https://gemini.google.com/u/2/usage?pli=1",
      "metricMode": "used",
      "menuBarStyle": "sparkle_only",
      "cooldownSec": 60
    }
    """.data(using: .utf8)!
    guard let decodedLegacy = SharedConfigStore.decodeAndValidate(from: legacyJSON) else {
        preconditionFailure("Expected legacy config JSON without autoRefreshMinutes to decode seamlessly")
    }
    precondition(decodedLegacy.autoRefreshMinutes == 10, "Missing autoRefreshMinutes must default to 10")
    precondition(decodedLegacy.menuBarStyle == "sparkle_only", "Must preserve existing sparkle_only menuBarStyle")
    precondition(decodedLegacy.metricMode == "used", "Must preserve existing metricMode")
    precondition(decodedLegacy.targetURL == "https://gemini.google.com/u/2/usage?pli=1", "Must preserve existing targetURL")

    // Test 6: Auto-refresh interval vs manual refresh gating (10 min default & 0 manual-only) + v4.3 normal cache footer
    let activeItems = [
        UsageItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now + 3600_000),
        UsageItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 3 * 86400_000),
    ]
    let cfg10 = SharedConfig(autoRefreshMinutes: 10)
    let vmJustNow = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 15_000, lastAttemptAtMs: now - 15_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(vmJustNow.footerStatusText == "刚刚同步", "Expected '刚刚同步' within 45s, got: \(vmJustNow.footerStatusText)")

    let vmAt50Sec = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 50_000, lastAttemptAtMs: now - 50_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(vmAt50Sec.footerStatusText == "1 分钟前同步", "Expected '1 分钟前同步' at 50s, got: \(vmAt50Sec.footerStatusText)")

    let vmAt5Min = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 5 * 60_000, lastAttemptAtMs: now - 5 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(!vmAt5Min.shouldTriggerRefresh(manual: false), "5 min < 10 min and not expired: must NOT auto-refresh")
    precondition(vmAt5Min.shouldTriggerRefresh(manual: true), "5 min manual click outside cooldown: MUST allow refresh")
    precondition(vmAt5Min.footerStatusText == "5 分钟前同步", "Normal 5 min cache must show '5 分钟前同步', got: \(vmAt5Min.footerStatusText)")
    precondition(vmAt5Min.footerTooltipText.contains("正常缓存中"), "Normal cache tooltip must state caching rule: \(vmAt5Min.footerTooltipText)")
    precondition(vmAt5Min.autoRefreshRuleValueText == "每 10 分钟", "Unexpected rule value text: \(vmAt5Min.autoRefreshRuleValueText)")

    let expiredItems = [
        UsageItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now - 1_000),
        UsageItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 3 * 86400_000),
    ]
    let vmAt5MinExpired = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 5 * 60_000, lastAttemptAtMs: now - 5 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: expiredItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(vmAt5MinExpired.shouldTriggerRefresh(manual: false), "5 min but just passed resetAtMs: MUST auto-refresh")

    let vmAt10Min = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 10 * 60_000, lastAttemptAtMs: now - 10 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(vmAt10Min.shouldTriggerRefresh(manual: false), "10 min >= 10 min threshold: MUST auto-refresh")

    let cfgManualOnly = SharedConfig(autoRefreshMinutes: 0)
    let vmManualOnly = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "ok", updatedAtMs: now - 60 * 60_000, lastAttemptAtMs: now - 60 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/1/usage", planTier: "ULTRA",
            items: expiredItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfgManualOnly,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(!vmManualOnly.shouldTriggerRefresh(manual: false), "autoRefreshMinutes == 0 must NEVER auto-refresh even when expired/stale")
    precondition(vmManualOnly.shouldTriggerRefresh(manual: true), "autoRefreshMinutes == 0 must still allow manual refresh")
    precondition(vmManualOnly.refreshButtonTooltip == "手动刷新（已设为仅手动）", "Unexpected manual-only tooltip")
    precondition(vmManualOnly.autoRefreshRuleValueText == "仅手动刷新", "Unexpected manual-only rule value text")

    let vmManualOnlyEmpty = UsageViewModel(
        previewSnapshot: .empty,
        previewConfig: cfgManualOnly,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(!vmManualOnlyEmpty.shouldTriggerRefresh(manual: false), "autoRefreshMinutes == 0 must NEVER auto-refresh even when empty")

    // Test 7: Honest & quiet transient error vs actionable user-intervention blocker notice
    let transientStaleVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "stale_error", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 10_000,
            cooldownUntilMs: now + 50_000, backoffUntilMs: now + 50_000, accountPath: "/u/0/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: "parse_timeout", errorText: "未检测到额度数字", source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(transientStaleVM.inlineNoticeText == nil, "Transient parse_timeout with history must NEVER show InlineNoticeCallout")
    precondition(transientStaleVM.footerStatusText == "5 分钟前 · 本次未更新", "Footer must honestly distinguish transient unupdated state: \(transientStaleVM.footerStatusText)")
    precondition(transientStaleVM.footerTooltipText.contains("刚才尝试同步超时"), "Footer tooltip must gently explain timeout: \(transientStaleVM.footerTooltipText)")
    precondition(transientStaleVM.footerTooltipText.contains("点右上角可重试"), "Footer tooltip must mention manual retry: \(transientStaleVM.footerTooltipText)")
    precondition(transientStaleVM.cooldownProgress > 0 && transientStaleVM.cooldownProgress <= 1.0, "Cooldown progress out of range")

    let transientSubMinuteVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "stale_error", updatedAtMs: now - 30_000, lastAttemptAtMs: now - 5_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: "parse_timeout", errorText: nil, source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(transientSubMinuteVM.footerStatusText == "刚刚 · 本次未更新", "Sub-minute transient state must show '刚刚 · 本次未更新', got: \(transientSubMinuteVM.footerStatusText)")

    let transientEmptyVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "error", updatedAtMs: 0, lastAttemptAtMs: now - 5_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: nil,
            items: [], summaryLines: [], errorCode: "parse_timeout", errorText: nil, source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(transientEmptyVM.inlineNoticeText == nil, "Transient timeout without history must also NOT show alarming InlineNoticeCallout")
    precondition(transientEmptyVM.emptyTransientHintText == "暂未同步到额度，可点右上角重试或查看原页", "Expected calm secondary hint when empty")

    let authBlockerVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 4, status: "stale_error", updatedAtMs: now - 600_000, lastAttemptAtMs: now - 8_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: "auth_required", errorText: "需要登录", source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(authBlockerVM.inlineNoticeText != nil, "Actionable auth_required must show compact InlineNoticeCallout")

    // Test 8: Strict URL guard rejects non-standard ports & userinfo; invalid_url is actionable blocker
    precondition(SharedConfigStore.validateUsageURL("https://gemini.google.com:8443/usage") == nil, "Must reject non-standard port")
    precondition(SharedConfigStore.validateUsageURL("https://user:pass@gemini.google.com/usage") == nil, "Must reject userinfo")
    precondition(SharedConfigStore.validateUsageURL("https://gemini.google.com/usage") != nil, "Must accept canonical /usage")
    precondition(UsageViewModel.blockerErrorCodes.contains("invalid_url"), "invalid_url must be in blockerErrorCodes")

    print("SWIFT_SELF_TEST: ALL_PASSED (v4.3.1 OSS hardened: URL port/userinfo guard + honest cache vs unupdated footer + built-in rules state + legacy config compat)")
}

// MARK: - Headless Offscreen 2x Retina Preview Renderer (--render-preview <dir>)

@MainActor
enum OffscreenPreviewRenderer {
    static func renderAll(to outputDirPath: String) throws {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let now = Date().timeIntervalSince1970 * 1000
        let sampleItems = [
            UsageItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now + 5_000_000),
            UsageItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 310_000_000),
        ]

        let cases: [(name: String, dark: Bool, showRules: Bool, vm: UsageViewModel)] = [
            (
                "light-normal.png",
                false,
                false,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 4, status: "ok", updatedAtMs: now - 15_000, lastAttemptAtMs: now - 15_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
            (
                "dark-normal.png",
                true,
                false,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 4, status: "ok", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 300_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
            (
                "dark-transient-honest.png",
                true,
                false,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 4, status: "stale_error", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 10_000,
                        cooldownUntilMs: now + 42_000, backoffUntilMs: now + 160_000, accountPath: "/u/0/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: "parse_timeout",
                        errorText: "未检测到额度数字", source: "silent_tab"
                    ),
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
            (
                "dark-rules-view.png",
                true,
                true,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 4, status: "ok", updatedAtMs: now - 120_000, lastAttemptAtMs: now - 120_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
            (
                "light-rules-view.png",
                false,
                true,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 4, status: "ok", updatedAtMs: now - 120_000, lastAttemptAtMs: now - 120_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/u/0/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
        ]

        for item in cases {
            let framed = ZStack {
                (item.dark ? Color(red: 0.11, green: 0.115, blue: 0.13) : Color(red: 0.94, green: 0.945, blue: 0.96))
                PopoverContentView(
                    viewModel: item.vm,
                    initialShowingRules: item.showRules,
                    onOpenSettingsMenu: { _ in }
                )
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(item.dark ? Color(red: 0.165, green: 0.172, blue: 0.19) : Color(red: 0.988, green: 0.99, blue: 0.995))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(item.dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(item.dark ? 0.42 : 0.12), radius: 14, y: 6)
                .padding(20)
            }
            .environment(\.colorScheme, item.dark ? .dark : .light)

            let hosting = NSHostingView(rootView: framed)
            hosting.appearance = NSAppearance(named: item.dark ? .darkAqua : .aqua)
            let fitting = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: fitting)
            hosting.layoutSubtreeIfNeeded()

            let scale: CGFloat = 2.0
            let pxW = max(1, Int(ceil(fitting.width * scale)))
            let pxH = max(1, Int(ceil(fitting.height * scale)))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                continue
            }
            rep.size = fitting
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            }
            NSGraphicsContext.restoreGraphicsState()

            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: dirURL.appendingPathComponent(item.name), options: .atomic)
            }
        }
        print("RENDER_PREVIEW: OK (\(cases.count) files -> \(dirURL.path))")
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    // Ignore process-wide SIGPIPE as an additional layer beside SO_NOSIGPIPE
    Darwin.signal(SIGPIPE, SIG_IGN)

    let args = CommandLine.arguments
    if args.contains("--self-test") {
        runSwiftSelfTests()
        exit(0)
    }
    if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        do {
            try OffscreenPreviewRenderer.renderAll(to: args[idx + 1])
            exit(0)
        } catch {
            fputs("RENDER_PREVIEW_ERROR: \(error)\n", stderr)
            exit(1)
        }
    }

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
