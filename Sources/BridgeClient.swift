import AppKit
import Darwin
import Foundation
import Security

// MARK: - Host Registration & Pending Bind Records

struct HostRecord: Codable, Sendable, Equatable {
    let connected: Bool
    let pid: Int32
    let profileDir: String?
    let socketPath: String
    let updatedAtMs: Double

    var isUnbound: Bool {
        profileDir == nil
    }

    enum CodingKeys: String, CodingKey {
        case connected
        case pid
        case profileDir
        case socketPath
        case updatedAtMs
    }

    init(
        connected: Bool = true,
        pid: Int32,
        profileDir: String?,
        socketPath: String,
        updatedAtMs: Double
    ) {
        self.connected = connected
        self.pid = pid
        if let raw = profileDir?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           BridgePaths.safeProfileKey(raw) != nil {
            self.profileDir = raw
        } else {
            self.profileDir = nil
        }
        self.socketPath = socketPath
        self.updatedAtMs = updatedAtMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let conn = try container.decodeIfPresent(Bool.self, forKey: .connected) ?? true
        let pid = try container.decode(Int32.self, forKey: .pid)
        let rawProfile = try container.decodeIfPresent(String.self, forKey: .profileDir)
        let sock = try container.decode(String.self, forKey: .socketPath)
        let updated = try container.decodeIfPresent(Double.self, forKey: .updatedAtMs) ?? 0
        self.init(connected: conn, pid: pid, profileDir: rawProfile, socketPath: sock, updatedAtMs: updated)
    }
}

struct PendingBindPayload: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let nonce: String
    let profileDir: String
    let createdAtMs: Int64
    let expiresAtMs: Int64
}

// MARK: - Secure Local State Paths (~/.gemini-usage/) & Strict Per-Profile Routing

enum BridgePaths {
    /// Injectable override used strictly by isolated `--self-test` runs.
    nonisolated(unsafe) static var customStateDir: URL? = nil

    static var stateDir: URL {
        if let customStateDir {
            return customStateDir
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini-usage", isDirectory: true)
    }

    static var hostsDir: URL {
        stateDir.appendingPathComponent("hosts", isDirectory: true)
    }

    static var snapshotsDir: URL {
        stateDir.appendingPathComponent("snapshots", isDirectory: true)
    }

    static var legacySnapshotURL: URL {
        stateDir.appendingPathComponent("snapshot.json")
    }

    static var configURL: URL {
        stateDir.appendingPathComponent("config.json")
    }

    static var pendingBindURL: URL {
        stateDir.appendingPathComponent("pending-bind.json")
    }

    static var profilesCacheURL: URL {
        stateDir.appendingPathComponent("chrome-profiles-cache.json")
    }

    static func hasSnapshot(for profileDir: String) -> Bool {
        guard let safeKey = safeProfileKey(profileDir) else { return false }
        let path = snapshotsDir.appendingPathComponent("\(safeKey).json").path
        return FileManager.default.fileExists(atPath: path)
    }

    /// Always resolves to a real Finder-openable folder (NEVER inside `.app/Contents/Resources/`
    /// where macOS Finder refuses to reveal child folders).
    static var extensionDirURL: URL {
        let fm = FileManager.default
        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("chrome-bridge", isDirectory: true)
        if fm.fileExists(atPath: sibling.appendingPathComponent("manifest.json").path) {
            return sibling
        }
        let synced = stateDir.appendingPathComponent("chrome-bridge", isDirectory: true)
        if fm.fileExists(atPath: synced.appendingPathComponent("manifest.json").path) {
            return synced
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("chrome-bridge", isDirectory: true),
           fm.fileExists(atPath: bundled.appendingPathComponent("manifest.json").path) {
            ensureSecureStateDirs()
            try? fm.removeItem(at: synced)
            if (try? fm.copyItem(at: bundled, to: synced)) != nil {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: synced.path)
                return synced
            }
            return bundled
        }
        return stateDir
    }

    /// Validates Chrome profile directory names against `^[A-Za-z0-9 _.-]+$`, rejects traversal
    /// (`..`, `/`, `\`, `.`), and normalizes spaces to `_` for snapshot filenames.
    static func safeProfileKey(_ dir: String) -> String? {
        guard !dir.isEmpty,
              dir != ".",
              dir != "..",
              !dir.contains(".."),
              !dir.contains("/"),
              !dir.contains("\\") else {
            return nil
        }

        for scalar in dir.unicodeScalars {
            let v = scalar.value
            let isUpper = (v >= 0x41 && v <= 0x5A)
            let isLower = (v >= 0x61 && v <= 0x7A)
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isAllowedPunct = (v == 0x20 || v == 0x5F || v == 0x2E || v == 0x2D) // ' ', '_', '.', '-'
            if !(isUpper || isLower || isDigit || isAllowedPunct) {
                return nil
            }
        }

        return dir.replacingOccurrences(of: " ", with: "_")
    }

    static func ensureSecureStateDirs() {
        let fm = FileManager.default
        for dir in [stateDir, hostsDir, snapshotsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    /// Resolves `~/.gemini-usage/snapshots/<safeKey>.json` and performs a one-time lazy migration
    /// from legacy `snapshot.json` ONLY for `"Default"` or the sole installed Chrome profile.
    static func snapshotURL(for profileDir: String, installedProfileDirs: [String]? = nil) -> URL {
        guard let safeKey = safeProfileKey(profileDir) else {
            return snapshotsDir.appendingPathComponent("__invalid_profile__.json")
        }
        let targetURL = snapshotsDir.appendingPathComponent("\(safeKey).json")
        migrateLegacySnapshotIfEligible(to: targetURL, profileDir: profileDir, installedProfileDirs: installedProfileDirs)
        return targetURL
    }

    private static func migrateLegacySnapshotIfEligible(
        to targetURL: URL,
        profileDir: String,
        installedProfileDirs: [String]?
    ) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: targetURL.path),
              fm.fileExists(atPath: legacySnapshotURL.path) else {
            return
        }

        let installed: [String]
        if let installedProfileDirs {
            installed = installedProfileDirs
        } else if customStateDir != nil {
            installed = []
        } else {
            installed = ChromeProfileScanner.scanProfiles()
                .filter(\.extensionInstalled)
                .map(\.dir)
        }

        let isEligible: Bool
        if installed.count == 1 {
            isEligible = (installed[0] == profileDir)
        } else if profileDir == "Default" {
            isEligible = installed.isEmpty || installed.contains("Default")
        } else {
            isEligible = false
        }

        guard isEligible,
              let legacyData = try? Data(contentsOf: legacySnapshotURL) else {
            return
        }

        ensureSecureStateDirs()
        if writeSecureFileAtomic(data: legacyData, to: targetURL) {
            try? fm.removeItem(at: legacySnapshotURL)
        }
    }

    @discardableResult
    static func writeSecureFileAtomic(data: Data, to destinationURL: URL) -> Bool {
        let fm = FileManager.default
        ensureSecureStateDirs()
        let parentDir = destinationURL.deletingLastPathComponent()
        let nonceSuffix = UUID().uuidString.lowercased()
        let tmpURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(nonceSuffix).tmp")
        do {
            try data.write(to: tmpURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: destinationURL)
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    private static func generateHexNonce16Bytes() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `~/.gemini-usage/pending-bind.json` with `0600` permissions and returns the 32-char lowercase hex nonce.
    static func writePendingBind(profileDir: String, ttlSec: Int = 45) -> String? {
        guard safeProfileKey(profileDir) != nil else { return nil }
        let clampedTTL = max(5, min(300, ttlSec))
        let nonce = generateHexNonce16Bytes()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let payload = PendingBindPayload(
            schemaVersion: SharedConfig.currentSchemaVersion,
            nonce: nonce,
            profileDir: profileDir,
            createdAtMs: nowMs,
            expiresAtMs: nowMs + Int64(clampedTTL) * 1000
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              writeSecureFileAtomic(data: data, to: pendingBindURL) else {
            return nil
        }
        return nonce
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    /// Reads `hosts/host-*.json`, verifying file/socket UID ownership, process liveness, and heartbeat freshness.
    static func liveHosts(nowMs: Double = Date().timeIntervalSince1970 * 1000) -> [HostRecord] {
        let fm = FileManager.default
        let allowedPrefix = stateDir.standardizedFileURL.path + "/"
        let myUid = Darwin.getuid()

        guard let names = try? fm.contentsOfDirectory(atPath: hostsDir.path) else {
            return []
        }

        var live: [HostRecord] = []
        for name in names where name.hasPrefix("host-") && name.hasSuffix(".json") {
            let url = hostsDir.appendingPathComponent(name)
            var fileStat = stat()
            guard Darwin.lstat(url.path, &fileStat) == 0,
                  (fileStat.st_mode & S_IFMT) == S_IFREG,
                  fileStat.st_uid == myUid else {
                continue
            }

            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(HostRecord.self, from: data),
                  record.connected,
                  isProcessAlive(record.pid) else {
                continue
            }

            // Guard against stale heartbeats (> 60s, unified with bridge-host STALE_HOST_TTL_MS) and PID reuse
            if record.updatedAtMs > 0 && (nowMs - record.updatedAtMs) > 60_000 {
                continue
            }

            let resolvedSock = URL(fileURLWithPath: record.socketPath).standardizedFileURL.path
            guard resolvedSock.hasPrefix(allowedPrefix) else { continue }

            var sockStat = stat()
            guard Darwin.lstat(resolvedSock, &sockStat) == 0,
                  (sockStat.st_mode & S_IFMT) == S_IFSOCK,
                  sockStat.st_uid == myUid else {
                continue
            }

            live.append(HostRecord(
                connected: record.connected,
                pid: record.pid,
                profileDir: record.profileDir,
                socketPath: resolvedSock,
                updatedAtMs: record.updatedAtMs
            ))
        }

        return live.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    /// Pure profile-matching selector: ONLY returns a socket whose `profileDir` strictly equals `profileDir`.
    static func selectSocketForProfile(_ profileDir: String, from hosts: [HostRecord]) -> String? {
        guard safeProfileKey(profileDir) != nil else { return nil }
        return hosts.first(where: { $0.profileDir == profileDir })?.socketPath
    }

    /// Strictly returns the Unix socket matching `profileDir`. NEVER falls back to another profile's socket.
    static func socketForProfile(_ profileDir: String) -> String? {
        selectSocketForProfile(profileDir, from: liveHosts())
    }
}

// MARK: - Shared Config Store (~/.gemini-usage/config.json, Schema v5)

@MainActor
final class SharedConfigStore {
    static let shared = SharedConfigStore()

    private struct LegacyProbe: Decodable {
        let schemaVersion: Int?
        let targetURL: String?
    }

    static func decodeAndValidate(from data: Data) -> SharedConfig? {
        guard var decoded = try? JSONDecoder().decode(SharedConfig.self, from: data) else {
            return nil
        }
        decoded.schemaVersion = SharedConfig.currentSchemaVersion
        decoded.activeProfileDir = SharedConfig.normalizeProfileDir(decoded.activeProfileDir)
        decoded.autoRefreshMinutes = SharedConfig.normalizeAutoRefreshMinutes(decoded.autoRefreshMinutes)
        decoded.cooldownSec = min(300, max(30, decoded.cooldownSec))
        decoded.metricMode = (decoded.metricMode == "used") ? "used" : "remaining"
        decoded.menuBarStyle = (decoded.menuBarStyle == "sparkle_percent") ? "sparkle_percent" : "sparkle_only"
        return decoded
    }

    func load() -> SharedConfig {
        guard let data = try? Data(contentsOf: BridgePaths.configURL),
              let decoded = Self.decodeAndValidate(from: data) else {
            return .default
        }
        if let probe = try? JSONDecoder().decode(LegacyProbe.self, from: data),
           (probe.schemaVersion ?? 0) < SharedConfig.currentSchemaVersion || probe.targetURL != nil {
            save(decoded)
        }
        return decoded
    }

    func save(_ config: SharedConfig) {
        var normalized = config
        normalized.schemaVersion = SharedConfig.currentSchemaVersion
        normalized.activeProfileDir = SharedConfig.normalizeProfileDir(normalized.activeProfileDir)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(normalized) else { return }
        BridgePaths.writeSecureFileAtomic(data: data, to: BridgePaths.configURL)
    }
}

// MARK: - Hardened Unix Domain Socket Client (20s Timeout + SO_NOSIGPIPE + UID/Path Verification)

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
        timeoutSec: Int = 20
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
            } else if n < 0 {
                return .failure(.ioFailed)
            } else {
                break
            }
        }

        let text = String(data: responseData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .success(text)
    }
}

// MARK: - Chrome-Only Profile Launcher (ProcessSingleton --profile-directory Routing)

enum ChromeLauncher {
    static let chromeBundleIdentifier = "com.google.Chrome"

    /// Pure testable helper building Chrome CLI arguments for profile-isolated launch.
    static func launchArguments(profileDir: String, urlString: String) -> [String] {
        let safeDir = SharedConfig.normalizeProfileDir(profileDir)
        if urlString.isEmpty {
            return ["--profile-directory=\(safeDir)"]
        }
        return ["--profile-directory=\(safeDir)", urlString]
    }

    static func locateChromeApplicationURL() -> URL? {
        let fm = FileManager.default
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleIdentifier),
           fm.fileExists(atPath: appURL.path) {
            return appURL
        }
        let systemChrome = URL(fileURLWithPath: "/Applications/Google Chrome.app", isDirectory: true)
        if fm.fileExists(atPath: systemChrome.path) {
            return systemChrome
        }
        let userChrome = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Google Chrome.app", isDirectory: true)
        if fm.fileExists(atPath: userChrome.path) {
            return userChrome
        }
        return nil
    }

    /// Launches Google Chrome targeting `profileDir` via `createsNewApplicationInstance = true` so macOS
    /// forwards `--profile-directory` into Chrome's ProcessSingleton even when Chrome is already running.
    /// NEVER falls back to Safari, Edge, or any default browser.
    @MainActor
    static func openInChrome(
        profileDir: String,
        urlString: String? = nil,
        presentAlertIfMissing: Bool = true
    ) {
        guard let chromeURL = locateChromeApplicationURL() else {
            if presentAlertIfMissing {
                presentChromeMissingAlert()
            }
            return
        }

        let safeDir = SharedConfig.normalizeProfileDir(profileDir)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        if let urlString, !urlString.isEmpty {
            config.arguments = launchArguments(profileDir: safeDir, urlString: urlString)
        } else {
            config.arguments = ["--profile-directory=\(safeDir)"]
        }

        NSWorkspace.shared.openApplication(at: chromeURL, configuration: config) { _, _ in }
    }

    @MainActor
    private static func presentChromeMissingAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "未检测到 Google Chrome"
        alert.informativeText = "本工具按 Google Chrome 账号配置（Profile）独立隔离额度，不会调用 Safari 或其他浏览器。请先将 Google Chrome 安装至「应用程序」目录后再试。"
        alert.addButton(withTitle: "好")
        alert.runModal()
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
