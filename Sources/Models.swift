import Foundation

// MARK: - Quota & Snapshot Models (v4.4.0, Strictly Invariant-Enforced)

struct QuotaItem: Codable, Identifiable, Sendable, Equatable {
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
    let profileDir: String?
    let planTier: String?
    let items: [QuotaItem]
    let summaryLines: [String]
    let errorCode: String?
    let errorText: String?
    let source: String

    static let empty = UsageSnapshot(
        schemaVersion: 5,
        status: "empty",
        updatedAtMs: 0,
        lastAttemptAtMs: 0,
        cooldownUntilMs: 0,
        backoffUntilMs: 0,
        accountPath: "/usage",
        profileDir: nil,
        planTier: nil,
        items: [],
        summaryLines: [],
        errorCode: nil,
        errorText: nil,
        source: "none"
    )

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case status
        case updatedAtMs
        case lastAttemptAtMs
        case cooldownUntilMs
        case backoffUntilMs
        case accountPath
        case profileDir
        case planTier
        case items
        case summaryLines
        case errorCode
        case errorText
        case source
    }

    init(
        schemaVersion: Int = 5,
        status: String,
        updatedAtMs: Double,
        lastAttemptAtMs: Double,
        cooldownUntilMs: Double,
        backoffUntilMs: Double,
        accountPath: String = "/usage",
        profileDir: String? = nil,
        planTier: String?,
        items: [QuotaItem],
        summaryLines: [String],
        errorCode: String?,
        errorText: String?,
        source: String
    ) {
        self.schemaVersion = schemaVersion
        self.status = status
        self.updatedAtMs = updatedAtMs
        self.lastAttemptAtMs = lastAttemptAtMs
        self.cooldownUntilMs = cooldownUntilMs
        self.backoffUntilMs = backoffUntilMs
        self.accountPath = accountPath
        self.profileDir = profileDir
        self.planTier = planTier
        self.items = items
        self.summaryLines = summaryLines
        self.errorCode = errorCode
        self.errorText = errorText
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 5
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "empty"
        self.updatedAtMs = try container.decodeIfPresent(Double.self, forKey: .updatedAtMs) ?? 0
        self.lastAttemptAtMs = try container.decodeIfPresent(Double.self, forKey: .lastAttemptAtMs) ?? 0
        self.cooldownUntilMs = try container.decodeIfPresent(Double.self, forKey: .cooldownUntilMs) ?? 0
        self.backoffUntilMs = try container.decodeIfPresent(Double.self, forKey: .backoffUntilMs) ?? 0
        self.accountPath = try container.decodeIfPresent(String.self, forKey: .accountPath) ?? "/usage"
        self.profileDir = try container.decodeIfPresent(String.self, forKey: .profileDir)
        self.planTier = try container.decodeIfPresent(String.self, forKey: .planTier)
        self.items = try container.decodeIfPresent([QuotaItem].self, forKey: .items) ?? []
        self.summaryLines = try container.decodeIfPresent([String].self, forKey: .summaryLines) ?? []
        self.errorCode = try container.decodeIfPresent(String.self, forKey: .errorCode)
        self.errorText = try container.decodeIfPresent(String.self, forKey: .errorText)
        self.source = try container.decodeIfPresent(String.self, forKey: .source) ?? "none"
    }

    var hasData: Bool {
        !items.isEmpty || !summaryLines.isEmpty
    }

    func tightestItem(at nowMs: Double) -> QuotaItem? {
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
        var dedup: [QuotaItem] = []
        var seenExact = Set<String>()

        for raw in items {
            let pct = min(100, max(0, raw.percent))
            let vk = raw.valueKind == "remaining" ? "remaining" : "used"
            let exactKey = "\(pct)|\(vk)|\(raw.resetText)|\(Int((raw.resetAtMs ?? 0) / 60_000))"
            guard seenExact.insert(exactKey).inserted else { continue }
            let kind = raw.canonicalKind
            dedup.append(QuotaItem(
                windowKind: kind,
                label: kind == "weekly" ? "每周用量" : "当前用量",
                percent: pct,
                valueKind: vk,
                resetText: raw.resetText,
                resetAtMs: raw.resetAtMs
            ))
        }

        var resolved: [QuotaItem] = []
        if dedup.count >= 2 {
            var a = dedup[0]
            var b = dedup[1]
            if a.canonicalKind == b.canonicalKind {
                let aMs = a.resetAtMs ?? Double.greatestFiniteMagnitude
                let bMs = b.resetAtMs ?? Double.greatestFiniteMagnitude
                let aIsCurrent = aMs <= bMs
                a = QuotaItem(
                    windowKind: aIsCurrent ? "current" : "weekly",
                    label: aIsCurrent ? "当前用量" : "每周用量",
                    percent: a.percent,
                    valueKind: a.valueKind,
                    resetText: a.resetText,
                    resetAtMs: a.resetAtMs
                )
                b = QuotaItem(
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
            var kind = only.canonicalKind
            if schemaVersion < 4,
               kind == "weekly",
               let resetAt = only.resetAtMs,
               (resetAt - updatedAtMs) <= 6 * 3600_000,
               !Self.hasMultiDayResetMarker(only.resetText) {
                kind = "current"
            }
            resolved = [QuotaItem(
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
            profileDir: profileDir,
            planTier: planTier,
            items: resolved,
            summaryLines: safeSummary,
            errorCode: errorCode,
            errorText: errorText,
            source: source
        )
    }
}

// MARK: - Shared Config (Schema v5, Seamless v4 Migration, Canonical /usage Only)

struct CustomChromeProfile: Codable, Sendable, Equatable {
    let dir: String
    let displayName: String
}

struct SharedConfig: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 5
    static let canonicalUsageURLString = "https://gemini.google.com/usage"
    static let canonicalUsageURL = URL(string: canonicalUsageURLString)!

    var schemaVersion: Int = SharedConfig.currentSchemaVersion
    var activeProfileDir: String = "Default"
    var autoRefreshMinutes: Int = 10 // 0 = manual only, 1...1440 = minutes
    var cooldownSec: Int = 60
    var metricMode: String = "remaining" // "remaining" | "used"
    var menuBarStyle: String = "sparkle_only" // "sparkle_only" | "sparkle_percent"
    var customProfiles: [CustomChromeProfile] = []

    static let `default` = SharedConfig()

    static func normalizeCustomProfiles(_ raw: [CustomChromeProfile]?) -> [CustomChromeProfile] {
        guard let raw else { return [] }
        var seen = Set<String>()
        var result: [CustomChromeProfile] = []
        for item in raw {
            let trimmedDir = item.dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedDir.isEmpty,
                  BridgePaths.safeProfileKey(trimmedDir) != nil,
                  !seen.contains(trimmedDir) else { continue }
            seen.insert(trimmedDir)
            let cleaned = ChromeProfileScanner.sanitizeDisplayName(item.displayName)
            let safeName = cleaned.isEmpty ? trimmedDir : cleaned
            result.append(CustomChromeProfile(dir: trimmedDir, displayName: safeName))
        }
        return result
    }

    static func normalizeAutoRefreshMinutes(_ raw: Int) -> Int {
        if raw == 0 { return 0 }
        if (1...1440).contains(raw) { return raw }
        return 10
    }

    static func normalizeProfileDir(_ raw: String?) -> String {
        guard let raw else { return "Default" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, BridgePaths.safeProfileKey(trimmed) != nil else {
            return "Default"
        }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case activeProfileDir
        case autoRefreshMinutes
        case cooldownSec
        case metricMode
        case menuBarStyle
        case customProfiles
    }

    init(
        schemaVersion: Int = SharedConfig.currentSchemaVersion,
        activeProfileDir: String = "Default",
        autoRefreshMinutes: Int = 10,
        cooldownSec: Int = 60,
        metricMode: String = "remaining",
        menuBarStyle: String = "sparkle_only",
        customProfiles: [CustomChromeProfile] = []
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.activeProfileDir = Self.normalizeProfileDir(activeProfileDir)
        self.autoRefreshMinutes = Self.normalizeAutoRefreshMinutes(autoRefreshMinutes)
        self.cooldownSec = min(300, max(30, cooldownSec))
        self.metricMode = (metricMode == "used") ? "used" : "remaining"
        self.menuBarStyle = (menuBarStyle == "sparkle_percent") ? "sparkle_percent" : "sparkle_only"
        self.customProfiles = Self.normalizeCustomProfiles(customProfiles)
    }

    /// Seamlessly decodes and migrates legacy v4 config.json (ignoring legacy targetURL while preserving
    /// autoRefreshMinutes, cooldownSec, metricMode, and menuBarStyle).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = Self.currentSchemaVersion
        let rawProfile = try container.decodeIfPresent(String.self, forKey: .activeProfileDir)
        self.activeProfileDir = Self.normalizeProfileDir(rawProfile)

        if let decodedAuto = try container.decodeIfPresent(Int.self, forKey: .autoRefreshMinutes) {
            self.autoRefreshMinutes = Self.normalizeAutoRefreshMinutes(decodedAuto)
        } else {
            self.autoRefreshMinutes = 10
        }

        let decodedCooldown = try container.decodeIfPresent(Int.self, forKey: .cooldownSec) ?? 60
        self.cooldownSec = min(300, max(30, decodedCooldown))

        let decodedMetric = try container.decodeIfPresent(String.self, forKey: .metricMode) ?? "remaining"
        self.metricMode = (decodedMetric == "used") ? "used" : "remaining"

        let decodedStyle = try container.decodeIfPresent(String.self, forKey: .menuBarStyle) ?? "sparkle_only"
        self.menuBarStyle = (decodedStyle == "sparkle_percent") ? "sparkle_percent" : "sparkle_only"

        let decodedCustom = try container.decodeIfPresent([CustomChromeProfile].self, forKey: .customProfiles)
        self.customProfiles = Self.normalizeCustomProfiles(decodedCustom)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(activeProfileDir, forKey: .activeProfileDir)
        try container.encode(autoRefreshMinutes, forKey: .autoRefreshMinutes)
        try container.encode(cooldownSec, forKey: .cooldownSec)
        try container.encode(metricMode, forKey: .metricMode)
        try container.encode(menuBarStyle, forKey: .menuBarStyle)
        if !customProfiles.isEmpty {
            try container.encode(customProfiles, forKey: .customProfiles)
        }
    }
}

// MARK: - Chrome Profile Discovery Models & Zero-PII Read-Only Scanner

enum ChromeProfileStatus: String, Codable, Sendable, Equatable {
    case connected
    case chromeClosed
    case extensionMissing
}

struct ChromeProfileInfo: Identifiable, Sendable, Equatable {
    let dir: String
    let displayName: String
    let extensionInstalled: Bool
    let isConnected: Bool

    var id: String { dir }

    var status: ChromeProfileStatus {
        if isConnected { return .connected }
        if extensionInstalled { return .chromeClosed }
        return .extensionMissing
    }
}

enum ChromeProfileScanner {
    static let extensionID = "nnicicidikekpkldgibphoolhpaaegjg"

    static var defaultChromeBaseDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
    }

    /// Strips email addresses and collapses whitespace so zero emails ever appear in UI or caches.
    static func sanitizeDisplayName(_ raw: String?) -> String {
        guard let raw else { return "" }
        let stripped = raw.replacingOccurrences(
            of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
            with: "",
            options: .regularExpression
        )
        let collapsed = stripped
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(64))
    }

    // Strict schema-level privacy firewall: ONLY decodes is_ephemeral, is_using_default_name, name, and gaia_name.
    // user_name (email) and gaia_id are intentionally omitted from CodingKeys and NEVER read into memory.
    private struct LocalStateFile: Decodable {
        let profile: ProfileSection?

        struct ProfileSection: Decodable {
            let infoCache: [String: InfoCacheEntry]?

            enum CodingKeys: String, CodingKey {
                case infoCache = "info_cache"
            }
        }

        struct InfoCacheEntry: Decodable {
            let isEphemeral: Bool?
            let isUsingDefaultName: Bool?
            let name: String?
            let gaiaName: String?

            enum CodingKeys: String, CodingKey {
                case isEphemeral = "is_ephemeral"
                case isUsingDefaultName = "is_using_default_name"
                case name
                case gaiaName = "gaia_name"
            }
        }
    }

    private struct PreferencesFile: Decodable {
        let extensions: ExtensionsSection?

        struct ExtensionsSection: Decodable {
            let settings: [String: ExtensionSetting]?
        }

        struct ExtensionSetting: Decodable {
            let state: Int?
            let hasDisableReasons: Bool

            enum CodingKeys: String, CodingKey {
                case state
                case disableReasons = "disable_reasons"
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.state = try container.decodeIfPresent(Int.self, forKey: .state)

                if !container.contains(.disableReasons) {
                    self.hasDisableReasons = false
                } else if (try? container.decodeNil(forKey: .disableReasons)) == true {
                    self.hasDisableReasons = false
                } else if let reasonsArray = try? container.decode([Int].self, forKey: .disableReasons) {
                    self.hasDisableReasons = !reasonsArray.isEmpty
                } else if let reasonsMask = try? container.decode(Int.self, forKey: .disableReasons) {
                    self.hasDisableReasons = (reasonsMask != 0)
                } else {
                    self.hasDisableReasons = true
                }
            }
        }
    }

    private struct ProfilesCacheFile: Decodable {
        let profiles: [CachedProfileEntry]?

        struct CachedProfileEntry: Decodable {
            let dir: String
            let displayName: String?
            let extensionInstalled: Bool?
        }
    }

    private static func readProfilesCache(from cacheURL: URL) -> [(dir: String, displayName: String, cachedInstalled: Bool)] {
        guard let data = try? Data(contentsOf: cacheURL) else { return [] }
        let rawEntries: [ProfilesCacheFile.CachedProfileEntry]
        if let wrapped = try? JSONDecoder().decode(ProfilesCacheFile.self, from: data),
           let list = wrapped.profiles {
            rawEntries = list
        } else if let plain = try? JSONDecoder().decode([ProfilesCacheFile.CachedProfileEntry].self, from: data) {
            rawEntries = plain
        } else {
            return []
        }

        var result: [(dir: String, displayName: String, cachedInstalled: Bool)] = []
        var seen = Set<String>()
        for entry in rawEntries {
            let dir = entry.dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dir.isEmpty, BridgePaths.safeProfileKey(dir) != nil, !seen.contains(dir) else { continue }
            seen.insert(dir)
            let cleaned = sanitizeDisplayName(entry.displayName)
            let display = cleaned.isEmpty ? dir : cleaned
            result.append((dir: dir, displayName: display, cachedInstalled: entry.extensionInstalled == true))
        }
        return result
    }

    static func scanProfiles(
        chromeBaseDir: URL = defaultChromeBaseDir,
        connectedProfileDirs: Set<String> = [],
        customProfiles: [CustomChromeProfile] = [],
        cacheURL: URL? = nil
    ) -> [ChromeProfileInfo] {
        let fm = FileManager.default
        let localStateURL = chromeBaseDir.appendingPathComponent("Local State")
        let effectiveCacheURL: URL? = cacheURL ?? (chromeBaseDir == defaultChromeBaseDir ? BridgePaths.profilesCacheURL : nil)

        var candidateMap: [String: (displayName: String, cachedInstalled: Bool)] = [:]
        var ephemeralDirs = Set<String>()
        var readLiveLocalState = false

        if let data = try? Data(contentsOf: localStateURL),
           let decoded = try? JSONDecoder().decode(LocalStateFile.self, from: data),
           let infoCache = decoded.profile?.infoCache,
           !infoCache.isEmpty {
            readLiveLocalState = true
            for (dir, entry) in infoCache {
                if entry.isEphemeral == true {
                    ephemeralDirs.insert(dir)
                    continue
                }
                guard BridgePaths.safeProfileKey(dir) != nil else { continue }
                let cleanName = sanitizeDisplayName(entry.name)
                let cleanGaia = sanitizeDisplayName(entry.gaiaName)
                let display: String
                if entry.isUsingDefaultName == true {
                    if !cleanGaia.isEmpty {
                        display = cleanGaia
                    } else if !cleanName.isEmpty {
                        display = cleanName
                    } else {
                        display = dir
                    }
                } else {
                    if !cleanName.isEmpty {
                        display = cleanName
                    } else if !cleanGaia.isEmpty {
                        display = cleanGaia
                    } else {
                        display = dir
                    }
                }
                candidateMap[dir] = (displayName: display, cachedInstalled: false)
            }
        }

        // Seamless fallback when macOS 15+ App Data Protection blocks direct access to Chrome's Local State.
        if !readLiveLocalState, let effectiveCacheURL {
            for cached in readProfilesCache(from: effectiveCacheURL) {
                candidateMap[cached.dir] = (displayName: cached.displayName, cachedInstalled: cached.cachedInstalled)
            }
        }

        // Merge any manually added Chrome profiles from config.json.
        for custom in SharedConfig.normalizeCustomProfiles(customProfiles) {
            if let existing = candidateMap[custom.dir] {
                let preferredName = (custom.displayName != custom.dir) ? custom.displayName : existing.displayName
                candidateMap[custom.dir] = (displayName: preferredName, cachedInstalled: existing.cachedInstalled)
            } else if !ephemeralDirs.contains(custom.dir) {
                candidateMap[custom.dir] = (displayName: custom.displayName, cachedInstalled: false)
            }
        }

        if candidateMap.isEmpty {
            let defaultDirURL = chromeBaseDir.appendingPathComponent("Default", isDirectory: true)
            var isDir: ObjCBool = false
            if !ephemeralDirs.contains("Default"),
               fm.fileExists(atPath: defaultDirURL.path, isDirectory: &isDir),
               isDir.boolValue {
                candidateMap["Default"] = (displayName: "Default", cachedInstalled: false)
            }
        }

        for connectedDir in connectedProfileDirs where candidateMap[connectedDir] == nil && !ephemeralDirs.contains(connectedDir) {
            guard BridgePaths.safeProfileKey(connectedDir) != nil else { continue }
            candidateMap[connectedDir] = (displayName: connectedDir, cachedInstalled: true)
        }

        let infos = candidateMap.map { (dir, meta) -> ChromeProfileInfo in
            let profileURL = chromeBaseDir.appendingPathComponent(dir, isDirectory: true)
            let isConn = connectedProfileDirs.contains(dir)
            let liveInstalled = isExtensionEnabled(in: profileURL)
            let knownFromSnapshot = !readLiveLocalState && BridgePaths.hasSnapshot(for: dir)
            let extInstalled = liveInstalled || meta.cachedInstalled || knownFromSnapshot || isConn
            return ChromeProfileInfo(
                dir: dir,
                displayName: meta.displayName,
                extensionInstalled: extInstalled,
                isConnected: isConn
            )
        }

        return infos.sorted { lhs, rhs in
            if lhs.extensionInstalled != rhs.extensionInstalled {
                return lhs.extensionInstalled && !rhs.extensionInstalled
            }
            if (lhs.dir == "Default") != (rhs.dir == "Default") {
                return lhs.dir == "Default"
            }
            return lhs.dir.localizedStandardCompare(rhs.dir) == .orderedAscending
        }
    }

    static func isExtensionEnabled(in profileDirURL: URL) -> Bool {
        let secureURL = profileDirURL.appendingPathComponent("Secure Preferences")
        let prefsURL = profileDirURL.appendingPathComponent("Preferences")

        let secureSetting = readExtensionSetting(from: secureURL)
        let prefsSetting = readExtensionSetting(from: prefsURL)

        guard secureSetting != nil || prefsSetting != nil else {
            return false
        }

        let effectiveState = secureSetting?.state ?? prefsSetting?.state ?? 1
        if effectiveState == 0 {
            return false
        }
        if let secureSetting {
            if secureSetting.hasDisableReasons { return false }
            if secureSetting.state == nil, prefsSetting?.hasDisableReasons == true {
                return false
            }
            return true
        }
        return !(prefsSetting?.hasDisableReasons ?? true)
    }

    private struct CachedSettingBox {
        let mtime: TimeInterval
        let size: UInt64
        let setting: PreferencesFile.ExtensionSetting?
    }

    private static let prefCacheLock = NSLock()
    private nonisolated(unsafe) static var prefSettingCache: [String: CachedSettingBox] = [:]

    private static func readExtensionSetting(from fileURL: URL) -> PreferencesFile.ExtensionSetting? {
        let fm = FileManager.default
        let path = fileURL.path
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let modDate = attrs[.modificationDate] as? Date,
              let sizeNum = attrs[.size] as? NSNumber else {
            prefCacheLock.lock()
            prefSettingCache.removeValue(forKey: path)
            prefCacheLock.unlock()
            return nil
        }
        let mtime = modDate.timeIntervalSince1970
        let size = sizeNum.uint64Value

        prefCacheLock.lock()
        if let cached = prefSettingCache[path], cached.mtime == mtime && cached.size == size {
            prefCacheLock.unlock()
            return cached.setting
        }
        prefCacheLock.unlock()

        let parsed: PreferencesFile.ExtensionSetting?
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(PreferencesFile.self, from: data) {
            parsed = decoded.extensions?.settings?[extensionID]
        } else {
            parsed = nil
        }

        prefCacheLock.lock()
        prefSettingCache[path] = CachedSettingBox(mtime: mtime, size: size, setting: parsed)
        prefCacheLock.unlock()
        return parsed
    }
}
