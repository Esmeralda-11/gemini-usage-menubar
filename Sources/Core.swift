import AppKit
import Darwin
import Foundation
import Security

// MARK: - Semantic Version Comparator (Strict Numeric Segments · Never Lexicographical)

enum SemanticVersion {
  struct Parsed: Comparable, Equatable, Sendable {
    let numbers: [Int]
    let prerelease: String?

    static func < (lhs: Parsed, rhs: Parsed) -> Bool {
      let count = max(lhs.numbers.count, rhs.numbers.count)
      for i in 0..<count {
        let l = i < lhs.numbers.count ? lhs.numbers[i] : 0
        let r = i < rhs.numbers.count ? rhs.numbers[i] : 0
        if l != r { return l < r }
      }
      switch (lhs.prerelease, rhs.prerelease) {
      case (.some, nil): return true
      case (nil, .some): return false
      case (.some(let lp), .some(let rp)):
        return lp.localizedStandardCompare(rp) == .orderedAscending
      case (nil, nil): return false
      }
    }
  }

  static func parse(_ raw: String?) -> Parsed? {
    guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
      return nil
    }
    if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
    if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
    var pre: String? = nil
    if let dash = s.firstIndex(of: "-") {
      let p = String(s[s.index(after: dash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
      pre = p.isEmpty ? nil : p
      s = String(s[..<dash])
    }
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty else { return nil }
    var nums: [Int] = []
    for p in parts {
      guard !p.isEmpty, p.allSatisfy(\.isNumber), let n = Int(p), n >= 0 else { return nil }
      nums.append(n)
    }
    return Parsed(numbers: nums, prerelease: pre)
  }

  static func compare(_ lhs: String?, _ rhs: String?) -> ComparisonResult? {
    guard let l = parse(lhs), let r = parse(rhs) else { return nil }
    if l < r { return .orderedAscending }
    if r < l { return .orderedDescending }
    return .orderedSame
  }

  static func isOlder(_ candidate: String?, than baseline: String?) -> Bool {
    compare(candidate, baseline) == .orderedAscending
  }
}

// MARK: - Quota & Snapshot Models (Schema v5 · Single Source of Truth · Zero-PII)

struct QuotaItem: Codable, Identifiable, Sendable, Equatable {
  let windowKind: String?
  let label: String
  let percent: Int
  let valueKind: String
  let resetText: String
  let resetAtMs: Double?
  let headingExplicit: Bool?

  enum CodingKeys: String, CodingKey {
    case windowKind, label, percent, valueKind, resetText, resetAtMs, headingExplicit
  }
  private enum LegacyWireKeys: String, CodingKey {
    case underscoreHeadingExplicit = "_headingExplicit"
  }

  init(
    windowKind: String? = nil, label: String = "", percent: Int, valueKind: String,
    resetText: String, resetAtMs: Double? = nil, headingExplicit: Bool? = nil
  ) {
    self.windowKind = windowKind
    self.percent = percent
    self.valueKind = valueKind
    self.resetText = resetText
    self.resetAtMs = resetAtMs
    self.headingExplicit = headingExplicit
    self.label = label.isEmpty ? ((windowKind == "weekly") ? "每周用量" : "当前用量") : label
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let lc = try? decoder.container(keyedBy: LegacyWireKeys.self)
    let wk = try c.decodeIfPresent(String.self, forKey: .windowKind)
    let pct: Int
    if let i = try? c.decode(Int.self, forKey: .percent) {
      pct = i
    } else if let d = try? c.decode(Double.self, forKey: .percent), d.isFinite {
      pct = Int(d.rounded())
    } else {
      throw DecodingError.dataCorruptedError(
        forKey: .percent, in: c, debugDescription: "Invalid percent")
    }
    let explicitFlag =
      try c.decodeIfPresent(Bool.self, forKey: .headingExplicit)
      ?? (try? lc?.decodeIfPresent(Bool.self, forKey: .underscoreHeadingExplicit))
    self.init(
      windowKind: wk,
      label: try c.decodeIfPresent(String.self, forKey: .label) ?? "",
      percent: pct,
      valueKind: try c.decodeIfPresent(String.self, forKey: .valueKind) ?? "used",
      resetText: try c.decodeIfPresent(String.self, forKey: .resetText) ?? "",
      resetAtMs: try c.decodeIfPresent(Double.self, forKey: .resetAtMs),
      headingExplicit: explicitFlag
    )
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(windowKind, forKey: .windowKind)
    try c.encode(label, forKey: .label)
    try c.encode(percent, forKey: .percent)
    try c.encode(valueKind, forKey: .valueKind)
    try c.encode(resetText, forKey: .resetText)
    try c.encodeIfPresent(resetAtMs, forKey: .resetAtMs)
  }

  var canonicalKind: String {
    if windowKind == "weekly" || windowKind == "current" { return windowKind! }
    return (label.contains("周") || label.lowercased().contains("week")) ? "weekly" : "current"
  }
  var id: String { "\(canonicalKind)-\(percent)-\(valueKind)-\(Int(resetAtMs ?? 0))" }
  var normalizedLabel: String { canonicalKind == "weekly" ? "每周用量" : "当前用量" }
  var remainingPercent: Int {
    let p = min(100, max(0, percent))
    return valueKind == "remaining" ? p : (100 - p)
  }
  var usedPercent: Int { 100 - remainingPercent }
  func displayPercent(metricMode: String) -> Int {
    metricMode == "used" ? usedPercent : remainingPercent
  }
  func isExpired(at nowMs: Double) -> Bool {
    guard let resetAtMs, resetAtMs > 0 else { return false }
    return nowMs >= resetAtMs
  }

  private static let multiDayRE =
    #"(\d{1,2}\s*月\s*\d{1,2}|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2}\b|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\b|(?:周|星期)[日天一二三四五六]|\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b|\d+\s*(?:天|d(?:ays?)?\b))"#
  static func hasMultiDayResetMarker(_ s: String) -> Bool {
    s.range(of: multiDayRE, options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func normalizeItems(_ rawItems: [QuotaItem], refMs: Double, legacySchema: Bool = false)
    -> [QuotaItem]
  {
    struct Entry {
      let rawKind: String?
      let isExplicit: Bool
      let kind: String
      let hasWeeklyHintInLabel: Bool
      let pct: Int
      let vk: String
      let text: String
      let ms: Double?
    }
    var dedup: [Entry] = []
    var seenByMetric: [String: Set<String>] = [:]
    for r in rawItems {
      let pct = min(100, max(0, r.percent))
      let vk = (r.valueKind == "remaining") ? "remaining" : "used"
      let text = String(ChromeProfileScanner.redactEmail(r.resetText).prefix(80))
      let ms = (r.resetAtMs != nil && r.resetAtMs! > 0 && r.resetAtMs!.isFinite) ? r.resetAtMs : nil
      let rawKind = (r.windowKind == "weekly" || r.windowKind == "current") ? r.windowKind : nil
      let bucket = ms.map { String(Int(($0 / 60_000.0).rounded())) } ?? "none"
      let metricKey = "\(pct)|\(vk)|\(text)|\(bucket)"
      if let prevKinds = seenByMetric[metricKey] {
        if prevKinds.contains("") || rawKind == nil || prevKinds.contains(rawKind!) {
          continue
        }
      }
      seenByMetric[metricKey, default: []].insert(rawKind ?? "")
      let isExp = !legacySchema && (r.headingExplicit ?? (rawKind != nil))
      let weeklyLabelHint = r.label.contains("周") || r.label.lowercased().contains("week")
      dedup.append(
        Entry(
          rawKind: rawKind, isExplicit: isExp, kind: r.canonicalKind,
          hasWeeklyHintInLabel: weeklyLabelHint, pct: pct, vk: vk, text: text, ms: ms))
    }
    guard !dedup.isEmpty else { return [] }
    if dedup.count == 1 {
      let o = dedup[0]
      let isShort =
        (o.ms != nil) && ((o.ms! - refMs) <= 6 * 3600_000) && !hasMultiDayResetMarker(o.text)
      var k = o.kind
      if !o.isExplicit && k == "weekly" && isShort {
        k = "current"
      } else if o.rawKind == nil && !o.hasWeeklyHintInLabel {
        k = "current"
      }
      return [
        QuotaItem(
          windowKind: k, percent: o.pct, valueKind: o.vk, resetText: o.text, resetAtMs: o.ms)
      ]
    }
    let a = dedup[0]
    let b = dedup[1]
    func weeklyScore(_ e: Entry) -> Int {
      var score =
        e.isExplicit
        ? (e.kind == "weekly" ? 100 : -100)
        : (e.rawKind != nil || e.hasWeeklyHintInLabel ? (e.kind == "weekly" ? 20 : -20) : 0)
      if hasMultiDayResetMarker(e.text) { score += 40 }
      if let m = e.ms {
        let hours = (m - refMs) / 3600_000.0
        if hours > 12 {
          score += 30
        } else if hours <= 6 {
          score -= 30
        }
      }
      return score
    }
    var ak = a.kind
    var bk = b.kind
    if a.rawKind == nil || b.rawKind == nil || ak == bk {
      let aIsCurrent: Bool
      if let am = a.ms, let bm = b.ms, abs(am - bm) > 30 * 60_000 {
        aIsCurrent = am < bm
      } else {
        aIsCurrent = weeklyScore(a) <= weeklyScore(b)
      }
      ak = aIsCurrent ? "current" : "weekly"
      bk = aIsCurrent ? "weekly" : "current"
    }
    return [
      QuotaItem(
        windowKind: ak, percent: a.pct, valueKind: a.vk, resetText: a.text, resetAtMs: a.ms),
      QuotaItem(
        windowKind: bk, percent: b.pct, valueKind: b.vk, resetText: b.text, resetAtMs: b.ms),
    ].sorted { $0.canonicalKind < $1.canonicalKind }
  }
}

struct UsageSnapshot: Codable, Sendable, Equatable {
  let schemaVersion: Int, status: String
  let updatedAtMs: Double, lastAttemptAtMs: Double, cooldownUntilMs: Double, backoffUntilMs: Double
  let accountPath: String, profileDir: String?, planTier: String?
  let items: [QuotaItem], summaryLines: [String]
  let errorCode: String?, errorText: String?, source: String

  static let empty = UsageSnapshot(
    status: "empty", updatedAtMs: 0, lastAttemptAtMs: 0, cooldownUntilMs: 0, backoffUntilMs: 0,
    planTier: nil, items: [], summaryLines: [], errorCode: nil, errorText: nil, source: "none")

  init(
    schemaVersion: Int = 5, status: String, updatedAtMs: Double, lastAttemptAtMs: Double,
    cooldownUntilMs: Double, backoffUntilMs: Double, accountPath: String = "/usage",
    profileDir: String? = nil, planTier: String?, items: [QuotaItem], summaryLines: [String],
    errorCode: String?, errorText: String?, source: String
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
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      schemaVersion: try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 5,
      status: try c.decodeIfPresent(String.self, forKey: .status) ?? "empty",
      updatedAtMs: try c.decodeIfPresent(Double.self, forKey: .updatedAtMs) ?? 0,
      lastAttemptAtMs: try c.decodeIfPresent(Double.self, forKey: .lastAttemptAtMs) ?? 0,
      cooldownUntilMs: try c.decodeIfPresent(Double.self, forKey: .cooldownUntilMs) ?? 0,
      backoffUntilMs: try c.decodeIfPresent(Double.self, forKey: .backoffUntilMs) ?? 0,
      accountPath: try c.decodeIfPresent(String.self, forKey: .accountPath) ?? "/usage",
      profileDir: try c.decodeIfPresent(String.self, forKey: .profileDir),
      planTier: try c.decodeIfPresent(String.self, forKey: .planTier),
      items: try c.decodeIfPresent([QuotaItem].self, forKey: .items) ?? [],
      summaryLines: try c.decodeIfPresent([String].self, forKey: .summaryLines) ?? [],
      errorCode: try c.decodeIfPresent(String.self, forKey: .errorCode),
      errorText: try c.decodeIfPresent(String.self, forKey: .errorText),
      source: try c.decodeIfPresent(String.self, forKey: .source) ?? "none"
    )
  }

  var hasData: Bool { !items.isEmpty || !summaryLines.isEmpty }
  func anyExpired(at nowMs: Double) -> Bool { items.contains { $0.isExpired(at: nowMs) } }
  func tightestItem(at nowMs: Double) -> QuotaItem? {
    guard !items.isEmpty else { return nil }
    let active = items.filter { !$0.isExpired(at: nowMs) }
    return (active.isEmpty ? items : active).min { $0.remainingPercent < $1.remainingPercent }
  }

  func sanitized(nowMs: Double = Date().timeIntervalSince1970 * 1000) -> UsageSnapshot {
    let resolved = QuotaItem.normalizeItems(
      items, refMs: updatedAtMs > 0 ? updatedAtMs : nowMs, legacySchema: schemaVersion < 4)
    let safeSummary =
      resolved.isEmpty
      ? Array(
        summaryLines.map { String(ChromeProfileScanner.redactEmail($0).prefix(80)) }.filter {
          !$0.isEmpty
        }.prefix(4)) : []
    let safeErr = errorText.map { String(ChromeProfileScanner.redactEmail($0).prefix(120)) }
    let safePath = (accountPath == "/usage" || accountPath == "/u/0/usage") ? accountPath : "/usage"
    return UsageSnapshot(
      schemaVersion: 5, status: status, updatedAtMs: updatedAtMs, lastAttemptAtMs: lastAttemptAtMs,
      cooldownUntilMs: cooldownUntilMs, backoffUntilMs: backoffUntilMs, accountPath: safePath,
      profileDir: profileDir, planTier: planTier, items: resolved, summaryLines: safeSummary,
      errorCode: errorCode, errorText: safeErr, source: source)
  }
}

// MARK: - Shared Config (Schema v5, Seamless v4 Migration Dropping targetURL)

struct CustomChromeProfile: Codable, Sendable, Equatable {
  let dir: String
  let displayName: String
}

struct SharedConfig: Codable, Sendable, Equatable {
  static let currentSchemaVersion = 5
  static let canonicalUsageURLString = "https://gemini.google.com/usage"
  static let `default` = SharedConfig()

  var schemaVersion: Int = 5, activeProfileDir: String = "Default", autoRefreshMinutes: Int = 10,
    cooldownSec: Int = 60
  var metricMode: String = "remaining", menuBarStyle: String = "sparkle_only",
    customProfiles: [CustomChromeProfile] = []

  static func normalizeAutoRefreshMinutes(_ raw: Int) -> Int { (0...1440).contains(raw) ? raw : 10 }
  static func normalizeProfileDir(_ raw: String?) -> String {
    guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
      BridgePaths.safeProfileKey(t) != nil
    else { return "Default" }
    return t
  }
  static func normalizeCustomProfiles(_ raw: [CustomChromeProfile]?) -> [CustomChromeProfile] {
    guard let raw else { return [] }
    var seen = Set<String>()
    var out: [CustomChromeProfile] = []
    for item in raw {
      let dir = item.dir.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !dir.isEmpty, BridgePaths.safeProfileKey(dir) != nil, seen.insert(dir).inserted else {
        continue
      }
      let clean = ChromeProfileScanner.sanitizeDisplayName(item.displayName)
      out.append(CustomChromeProfile(dir: dir, displayName: clean.isEmpty ? dir : clean))
    }
    return out
  }

  init(
    schemaVersion: Int = 5, activeProfileDir: String = "Default", autoRefreshMinutes: Int = 10,
    cooldownSec: Int = 60, metricMode: String = "remaining", menuBarStyle: String = "sparkle_only",
    customProfiles: [CustomChromeProfile] = []
  ) {
    self.schemaVersion = 5
    self.activeProfileDir = Self.normalizeProfileDir(activeProfileDir)
    self.autoRefreshMinutes = Self.normalizeAutoRefreshMinutes(autoRefreshMinutes)
    self.cooldownSec = min(300, max(30, cooldownSec))
    self.metricMode = (metricMode == "used") ? "used" : "remaining"
    self.menuBarStyle = (menuBarStyle == "sparkle_percent") ? "sparkle_percent" : "sparkle_only"
    self.customProfiles = Self.normalizeCustomProfiles(customProfiles)
  }

  enum CodingKeys: String, CodingKey {
    case schemaVersion, activeProfileDir, autoRefreshMinutes, cooldownSec, metricMode, menuBarStyle,
      customProfiles
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      activeProfileDir: Self.normalizeProfileDir(
        try c.decodeIfPresent(String.self, forKey: .activeProfileDir)),
      autoRefreshMinutes: try c.decodeIfPresent(Int.self, forKey: .autoRefreshMinutes) ?? 10,
      cooldownSec: try c.decodeIfPresent(Int.self, forKey: .cooldownSec) ?? 60,
      metricMode: try c.decodeIfPresent(String.self, forKey: .metricMode) ?? "remaining",
      menuBarStyle: try c.decodeIfPresent(String.self, forKey: .menuBarStyle) ?? "sparkle_only",
      customProfiles: try c.decodeIfPresent([CustomChromeProfile].self, forKey: .customProfiles)
        ?? []
    )
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(5, forKey: .schemaVersion)
    try c.encode(activeProfileDir, forKey: .activeProfileDir)
    try c.encode(autoRefreshMinutes, forKey: .autoRefreshMinutes)
    try c.encode(cooldownSec, forKey: .cooldownSec)
    try c.encode(metricMode, forKey: .metricMode)
    try c.encode(menuBarStyle, forKey: .menuBarStyle)
    if !customProfiles.isEmpty { try c.encode(customProfiles, forKey: .customProfiles) }
  }
}

struct SharedConfigStore: Sendable {
  static let shared = SharedConfigStore()
  private struct LegacyProbe: Decodable {
    let schemaVersion: Int?
    let targetURL: String?
  }

  static func decodeAndValidate(from data: Data) -> SharedConfig? {
    try? JSONDecoder().decode(SharedConfig.self, from: data)
  }

  func load(fallbackProfileDir: String = "Default", createIfMissing: Bool = false) -> SharedConfig {
    guard let data = try? Data(contentsOf: BridgePaths.configURL),
      let cfg = Self.decodeAndValidate(from: data)
    else {
      let initial = SharedConfig(activeProfileDir: fallbackProfileDir)
      if createIfMissing { save(initial) }
      return initial
    }
    if let p = try? JSONDecoder().decode(LegacyProbe.self, from: data),
      (p.schemaVersion ?? 0) < 5 || p.targetURL != nil
    {
      save(cfg)
    }
    return cfg
  }

  func save(_ cfg: SharedConfig) {
    _ = BridgePaths.writeJSON(
      SharedConfig(
        activeProfileDir: cfg.activeProfileDir, autoRefreshMinutes: cfg.autoRefreshMinutes,
        cooldownSec: cfg.cooldownSec, metricMode: cfg.metricMode, menuBarStyle: cfg.menuBarStyle,
        customProfiles: cfg.customProfiles), to: BridgePaths.configURL)
  }
}

// MARK: - Chrome Profile Discovery & Zero-PII Scanner

enum ChromeProfileStatus: String, Codable, Sendable, Equatable {
  case connected, chromeClosed, extensionMissing
}

struct ChromeProfileInfo: Identifiable, Sendable, Equatable {
  let dir: String, displayName: String, extensionInstalled: Bool, isConnected: Bool
  var id: String { dir }
  var status: ChromeProfileStatus {
    isConnected ? .connected : (extensionInstalled ? .chromeClosed : .extensionMissing)
  }
}

struct CachedChromeProfile: Codable, Sendable, Equatable {
  let dir: String
  let displayName: String
  let extensionInstalled: Bool
}

enum ChromeProfileScanner {
  static let extensionID = "nnicicidikekpkldgibphoolhpaaegjg"

  static var defaultChromeBaseDir: URL {
    if let env = ProcessInfo.processInfo.environment["GEMINI_USAGE_CHROME_DIR"]?.trimmingCharacters(
      in: .whitespacesAndNewlines), !env.isEmpty
    {
      return URL(fileURLWithPath: env, isDirectory: true)
    }
    return BridgePaths.resolvedHomeDir.appendingPathComponent(
      "Library/Application Support/Google/Chrome", isDirectory: true)
  }

  static func redactEmail(_ raw: String?) -> String {
    guard let raw else { return "" }
    return raw.replacingOccurrences(
      of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, with: "", options: .regularExpression
    )
    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func sanitizeDisplayName(_ raw: String?) -> String { String(redactEmail(raw).prefix(64)) }

  // Privacy firewall: NEVER decodes user_name or gaia_id.
  private struct LocalStateFile: Decodable {
    let profile: ProfileSection?
    struct ProfileSection: Decodable {
      let infoCache: [String: InfoEntry]?
      enum CodingKeys: String, CodingKey { case infoCache = "info_cache" }
    }
    struct InfoEntry: Decodable {
      let isEphemeral: Bool?, isUsingDefaultName: Bool?, name: String?, gaiaName: String?
      enum CodingKeys: String, CodingKey {
        case isEphemeral = "is_ephemeral", isUsingDefaultName = "is_using_default_name", name,
          gaiaName = "gaia_name"
      }
    }
  }

  private struct PreferencesFile: Decodable {
    let extensions: ExtensionsSection?
    struct ExtensionsSection: Decodable { let settings: [String: ExtensionSetting]? }
    struct ExtensionSetting: Decodable {
      let state: Int?, hasDisableReasons: Bool
      enum CodingKeys: String, CodingKey { case state, disableReasons = "disable_reasons" }
      init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try c.decodeIfPresent(Int.self, forKey: .state)
        if !c.contains(.disableReasons) || ((try? c.decodeNil(forKey: .disableReasons)) == true) {
          self.hasDisableReasons = false
        } else if let arr = try? c.decode([Int].self, forKey: .disableReasons) {
          self.hasDisableReasons = !arr.isEmpty
        } else if let mask = try? c.decode(Int.self, forKey: .disableReasons) {
          self.hasDisableReasons = (mask != 0)
        } else {
          self.hasDisableReasons = true
        }
      }
    }
  }

  private struct CacheEnvelope: Codable {
    let schemaVersion: Int?, updatedAtMs: Int64?, profiles: [RawEntry]?
    struct RawEntry: Codable {
      let dir: String
      let displayName: String?
      let extensionInstalled: Bool?
    }
  }

  static func readProfilesCache(from cacheURL: URL = BridgePaths.profilesCacheURL)
    -> [CachedChromeProfile]
  {
    guard let data = try? Data(contentsOf: cacheURL) else { return [] }
    let entries =
      ((try? JSONDecoder().decode(CacheEnvelope.self, from: data))?.profiles)
      ?? ((try? JSONDecoder().decode([CacheEnvelope.RawEntry].self, from: data)) ?? [])
    var seen = Set<String>()
    var out: [CachedChromeProfile] = []
    for e in entries {
      let dir = e.dir.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !dir.isEmpty, BridgePaths.safeProfileKey(dir) != nil, seen.insert(dir).inserted else {
        continue
      }
      let clean = sanitizeDisplayName(e.displayName)
      out.append(
        CachedChromeProfile(
          dir: dir, displayName: clean.isEmpty ? dir : clean,
          extensionInstalled: e.extensionInstalled == true))
    }
    return out
  }

  @discardableResult
  static func writeProfilesCache(
    _ profiles: [CachedChromeProfile], to cacheURL: URL = BridgePaths.profilesCacheURL
  ) -> Bool {
    var seen = Set<String>()
    var clean: [CacheEnvelope.RawEntry] = []
    for p in profiles {
      let dir = p.dir.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !dir.isEmpty, BridgePaths.safeProfileKey(dir) != nil, seen.insert(dir).inserted else {
        continue
      }
      let name = sanitizeDisplayName(p.displayName)
      clean.append(
        .init(
          dir: dir, displayName: name.isEmpty ? dir : name, extensionInstalled: p.extensionInstalled
        ))
    }
    guard !clean.isEmpty else { return false }
    clean.sort { (a, b) in
      (a.dir == "Default") != (b.dir == "Default")
        ? (a.dir == "Default") : (a.dir.localizedStandardCompare(b.dir) == .orderedAscending)
    }
    return BridgePaths.writeJSON(
      CacheEnvelope(
        schemaVersion: 5, updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000), profiles: clean),
      to: cacheURL)
  }

  private struct CachedLocalState {
    let mtime: TimeInterval
    let size: UInt64
    let entries: [(dir: String, displayName: String)]
    let ephemeralDirs: Set<String>
  }
  private static let localStateLock = NSLock()
  private nonisolated(unsafe) static var localStateCache: [String: CachedLocalState] = [:]

  static func scanLiveLocalState(chromeBaseDir: URL = defaultChromeBaseDir) -> (
    profiles: [CachedChromeProfile], ephemeralDirs: Set<String>
  )? {
    let localStateURL = chromeBaseDir.appendingPathComponent("Local State")
    let path = localStateURL.path
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
      let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
      let size = (attrs[.size] as? NSNumber)?.uint64Value
    else {
      localStateLock.lock()
      localStateCache.removeValue(forKey: path)
      localStateLock.unlock()
      return nil
    }

    localStateLock.lock()
    let cached = localStateCache[path]
    localStateLock.unlock()

    let entries: [(dir: String, displayName: String)]
    let ephemeral: Set<String>

    if let cached, cached.mtime == mtime && cached.size == size {
      entries = cached.entries
      ephemeral = cached.ephemeralDirs
    } else {
      guard let decoded = BridgePaths.readJSON(LocalStateFile.self, from: localStateURL),
        let infoCache = decoded.profile?.infoCache, !infoCache.isEmpty
      else { return nil }
      var parsedEntries: [(dir: String, displayName: String)] = []
      var parsedEphemeral = Set<String>()
      for (rawDir, entry) in infoCache {
        let dir = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if entry.isEphemeral == true {
          parsedEphemeral.insert(dir)
          continue
        }
        guard BridgePaths.safeProfileKey(dir) != nil else { continue }
        let cn = sanitizeDisplayName(entry.name)
        let cg = sanitizeDisplayName(entry.gaiaName)
        let display =
          (entry.isUsingDefaultName == true)
          ? (!cg.isEmpty ? cg : (!cn.isEmpty ? cn : dir))
          : (!cn.isEmpty ? cn : (!cg.isEmpty ? cg : dir))
        parsedEntries.append((dir: dir, displayName: display))
      }
      entries = parsedEntries
      ephemeral = parsedEphemeral
      localStateLock.lock()
      localStateCache[path] = CachedLocalState(
        mtime: mtime, size: size, entries: parsedEntries, ephemeralDirs: parsedEphemeral)
      localStateLock.unlock()
    }

    let list = entries.map { item in
      CachedChromeProfile(
        dir: item.dir, displayName: item.displayName,
        extensionInstalled: isExtensionEnabled(
          in: chromeBaseDir.appendingPathComponent(item.dir, isDirectory: true)))
    }
    return (list, ephemeral)
  }

  static func scanProfiles(
    chromeBaseDir: URL = defaultChromeBaseDir, connectedProfileDirs: Set<String> = [],
    customProfiles: [CustomChromeProfile] = [], cacheURL: URL? = nil
  ) -> [ChromeProfileInfo] {
    let effectiveCache =
      cacheURL ?? (chromeBaseDir == defaultChromeBaseDir ? BridgePaths.profilesCacheURL : nil)
    var map: [String: (displayName: String, cachedInstalled: Bool)] = [:]
    var ephemeral = Set<String>()
    var readLive = false

    if let live = scanLiveLocalState(chromeBaseDir: chromeBaseDir) {
      readLive = true
      ephemeral = live.ephemeralDirs
      for p in live.profiles { map[p.dir] = (p.displayName, p.extensionInstalled) }
    } else if let effectiveCache {
      for c in readProfilesCache(from: effectiveCache) {
        map[c.dir] = (c.displayName, c.extensionInstalled)
      }
    }
    for custom in SharedConfig.normalizeCustomProfiles(customProfiles) {
      if let cur = map[custom.dir] {
        map[custom.dir] = (
          (custom.displayName != custom.dir) ? custom.displayName : cur.displayName,
          cur.cachedInstalled
        )
      } else if !ephemeral.contains(custom.dir) {
        map[custom.dir] = (custom.displayName, false)
      }
    }
    if map.isEmpty, !ephemeral.contains("Default") {
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(
        atPath: chromeBaseDir.appendingPathComponent("Default").path, isDirectory: &isDir),
        isDir.boolValue
      {
        map["Default"] = ("Default", false)
      }
    }
    for dir in connectedProfileDirs
    where map[dir] == nil && !ephemeral.contains(dir) && BridgePaths.safeProfileKey(dir) != nil {
      map[dir] = (dir, true)
    }
    return map.map { (dir, meta) in
      let isConn = connectedProfileDirs.contains(dir)
      let liveExt = isExtensionEnabled(
        in: chromeBaseDir.appendingPathComponent(dir, isDirectory: true))
      return ChromeProfileInfo(
        dir: dir, displayName: meta.displayName,
        extensionInstalled: liveExt || meta.cachedInstalled
          || (!readLive && BridgePaths.hasSnapshot(for: dir)) || isConn, isConnected: isConn)
    }.sorted { a, b in
      if a.extensionInstalled != b.extensionInstalled {
        return a.extensionInstalled && !b.extensionInstalled
      }
      return (a.dir == "Default") != (b.dir == "Default")
        ? (a.dir == "Default") : (a.dir.localizedStandardCompare(b.dir) == .orderedAscending)
    }
  }

  static func isExtensionEnabled(in profileDirURL: URL) -> Bool {
    let sec = readExtensionSetting(from: profileDirURL.appendingPathComponent("Secure Preferences"))
    let prf = readExtensionSetting(from: profileDirURL.appendingPathComponent("Preferences"))
    guard sec != nil || prf != nil else { return false }
    if (sec?.state ?? prf?.state ?? 1) == 0 { return false }
    if let sec {
      return !sec.hasDisableReasons && !(sec.state == nil && prf?.hasDisableReasons == true)
    }
    return !(prf?.hasDisableReasons ?? true)
  }

  private struct CachedBox {
    let mtime: TimeInterval
    let size: UInt64
    let setting: PreferencesFile.ExtensionSetting?
  }
  private static let prefLock = NSLock()
  private nonisolated(unsafe) static var prefCache: [String: CachedBox] = [:]

  private static func readExtensionSetting(from url: URL) -> PreferencesFile.ExtensionSetting? {
    let path = url.path
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
      let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
      let size = (attrs[.size] as? NSNumber)?.uint64Value
    else {
      prefLock.lock()
      prefCache.removeValue(forKey: path)
      prefLock.unlock()
      return nil
    }
    prefLock.lock()
    if let hit = prefCache[path], hit.mtime == mtime && hit.size == size {
      prefLock.unlock()
      return hit.setting
    }
    prefLock.unlock()
    let parsed = BridgePaths.readJSON(PreferencesFile.self, from: url)?.extensions?.settings?[
      extensionID]
    prefLock.lock()
    prefCache[path] = CachedBox(mtime: mtime, size: size, setting: parsed)
    prefLock.unlock()
    return parsed
  }
}

// MARK: - Host Registration, State Paths (~/.gemini-usage) & Unix Socket Client

struct HostRecord: Codable, Sendable, Equatable {
  let connected: Bool, pid: Int32, profileDir: String?, socketPath: String, updatedAtMs: Double,
    schemaVersion: Int, extVersion: String?

  init(
    connected: Bool = true, pid: Int32, profileDir: String?, socketPath: String,
    updatedAtMs: Double, schemaVersion: Int = 5, extVersion: String? = nil
  ) {
    self.connected = connected
    self.pid = pid
    self.socketPath = socketPath
    self.updatedAtMs = updatedAtMs
    self.schemaVersion = schemaVersion
    let t = profileDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.profileDir = (!t.isEmpty && BridgePaths.safeProfileKey(t) != nil) ? t : nil
    let v = ChromeProfileScanner.redactEmail(extVersion).trimmingCharacters(
      in: .whitespacesAndNewlines)
    self.extVersion = v.isEmpty ? nil : String(v.prefix(32))
  }

  enum CodingKeys: String, CodingKey {
    case connected, pid, profileDir, socketPath, updatedAtMs, schemaVersion, extVersion
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      connected: try c.decodeIfPresent(Bool.self, forKey: .connected) ?? true,
      pid: try c.decode(Int32.self, forKey: .pid),
      profileDir: try c.decodeIfPresent(String.self, forKey: .profileDir),
      socketPath: try c.decode(String.self, forKey: .socketPath),
      updatedAtMs: try c.decodeIfPresent(Double.self, forKey: .updatedAtMs) ?? 0,
      schemaVersion: try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 5,
      extVersion: try c.decodeIfPresent(String.self, forKey: .extVersion))
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(connected, forKey: .connected)
    try c.encode(pid, forKey: .pid)
    if let profileDir {
      try c.encode(profileDir, forKey: .profileDir)
    } else {
      try c.encodeNil(forKey: .profileDir)
    }
    try c.encode(socketPath, forKey: .socketPath)
    try c.encode(updatedAtMs, forKey: .updatedAtMs)
    try c.encode(schemaVersion, forKey: .schemaVersion)
    try c.encodeIfPresent(extVersion, forKey: .extVersion)
  }
}

struct PendingBindPayload: Codable, Sendable, Equatable {
  let schemaVersion: Int
  let nonce: String
  let profileDir: String
  let createdAtMs: Int64
  let expiresAtMs: Int64
}

enum BridgePaths {
  static let staleHostTTLMs: Double = 180_000
  nonisolated(unsafe) static var customStateDir: URL? = nil

  static var resolvedHomeDir: URL {
    if let h = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(
      in: .whitespacesAndNewlines), !h.isEmpty, h.hasPrefix("/")
    {
      return URL(fileURLWithPath: h, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
  }

  static var stateDir: URL {
    customStateDir ?? resolvedHomeDir.appendingPathComponent(".gemini-usage", isDirectory: true)
  }
  static var hostsDir: URL { stateDir.appendingPathComponent("hosts", isDirectory: true) }
  static var snapshotsDir: URL { stateDir.appendingPathComponent("snapshots", isDirectory: true) }
  static var legacySnapshotURL: URL { stateDir.appendingPathComponent("snapshot.json") }
  static var configURL: URL { stateDir.appendingPathComponent("config.json") }
  static var pendingBindURL: URL { stateDir.appendingPathComponent("pending-bind.json") }
  static var profilesCacheURL: URL { stateDir.appendingPathComponent("chrome-profiles-cache.json") }
  static var bootLogURL: URL { stateDir.appendingPathComponent("host-boot.log") }

  static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
  }

  @discardableResult
  static func writeJSON<T: Encodable>(_ value: T, to url: URL) -> Bool {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(value) else { return false }
    return writeSecureFileAtomic(data: data, to: url)
  }

  static func hasSnapshot(for profileDir: String) -> Bool {
    guard let key = safeProfileKey(profileDir) else { return false }
    return FileManager.default.fileExists(
      atPath: snapshotsDir.appendingPathComponent("\(key).json").path)
  }

  static var extensionDirURL: URL {
    let fm = FileManager.default
    let sibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(
      "chrome-bridge", isDirectory: true)
    if fm.fileExists(atPath: sibling.appendingPathComponent("manifest.json").path) {
      return sibling
    }
    let synced = stateDir.appendingPathComponent("chrome-bridge", isDirectory: true)
    if fm.fileExists(atPath: synced.appendingPathComponent("manifest.json").path) { return synced }
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent(
      "chrome-bridge", isDirectory: true),
      fm.fileExists(atPath: bundled.appendingPathComponent("manifest.json").path)
    {
      ensureSecureStateDirs()
      try? fm.removeItem(at: synced)
      if (try? fm.copyItem(at: bundled, to: synced)) != nil {
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: synced.path)
        return synced
      }
    }
    return stateDir
  }

  static func safeProfileKey(_ dir: String) -> String? {
    guard !dir.isEmpty, dir != ".", dir != "..", !dir.contains(".."), !dir.contains("/"),
      !dir.contains("\\")
    else { return nil }
    for s in dir.unicodeScalars {
      let v = s.value
      if !((v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39)
        || v == 0x20 || v == 0x5F || v == 0x2E || v == 0x2D)
      {
        return nil
      }
    }
    return dir.replacingOccurrences(of: " ", with: "_")
  }

  static func ensureSecureStateDirs() {
    let fm = FileManager.default
    for d in [stateDir, hostsDir, snapshotsDir] {
      try? fm.createDirectory(
        at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
    }
  }

  static func snapshotURL(for profileDir: String, installedProfileDirs: [String]? = nil) -> URL {
    guard let key = safeProfileKey(profileDir) else {
      return snapshotsDir.appendingPathComponent("__invalid_profile__.json")
    }
    let target = snapshotsDir.appendingPathComponent("\(key).json")
    let fm = FileManager.default
    if !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacySnapshotURL.path) {
      let installed =
        installedProfileDirs
        ?? (customStateDir != nil
          ? [] : ChromeProfileScanner.scanProfiles().filter(\.extensionInstalled).map(\.dir))
      if (installed.count == 1 && installed[0] == profileDir)
        || (profileDir == "Default" && (installed.isEmpty || installed.contains("Default"))),
        let raw = try? Data(contentsOf: legacySnapshotURL)
      {
        let out =
          (try? JSONDecoder().decode(UsageSnapshot.self, from: raw)).flatMap {
            try? JSONEncoder().encode($0.sanitized())
          } ?? raw
        if writeSecureFileAtomic(data: out, to: target) {
          try? fm.removeItem(at: legacySnapshotURL)
        }
      }
    }
    return target
  }

  @discardableResult
  static func writeSecureFileAtomic(data: Data, to dst: URL) -> Bool {
    ensureSecureStateDirs()
    let parent = dst.deletingLastPathComponent()
    try? FileManager.default.createDirectory(
      at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let tmp = parent.appendingPathComponent(
      ".\(dst.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.lowercased()).tmp"
    )
    let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    guard fd >= 0 else { return false }
    var written = 0
    while written < data.count {
      let n = data.withUnsafeBytes {
        $0.baseAddress.map { Darwin.write(fd, $0.advanced(by: written), data.count - written) }
          ?? -1
      }
      if n > 0 { written += n } else if n < 0 && errno == EINTR { continue } else { break }
    }
    Darwin.close(fd)
    guard written == data.count else {
      _ = Darwin.unlink(tmp.path)
      return false
    }
    _ = Darwin.chmod(tmp.path, 0o600)
    guard Darwin.rename(tmp.path, dst.path) == 0 else {
      _ = Darwin.unlink(tmp.path)
      return false
    }
    return true
  }

  static func writePendingBind(profileDir: String, ttlSec: Int = 45) -> String? {
    guard safeProfileKey(profileDir) != nil else { return nil }
    var bytes = [UInt8](repeating: 0, count: 16)
    if SecRandomCopyBytes(kSecRandomDefault, 16, &bytes) != errSecSuccess {
      for i in 0..<16 { bytes[i] = UInt8.random(in: 0...255) }
    }
    let nonce = bytes.map { String(format: "%02x", $0) }.joined()
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    return writeJSON(
      PendingBindPayload(
        schemaVersion: 5, nonce: nonce, profileDir: profileDir, createdAtMs: now,
        expiresAtMs: now + Int64(max(5, min(300, ttlSec))) * 1000), to: pendingBindURL)
      ? nonce : nil
  }

  static func isProcessAlive(_ pid: Int32) -> Bool {
    pid > 0 && (Darwin.kill(pid, 0) == 0 || errno == EPERM)
  }

  static func isHostRecordAlive(_ rec: HostRecord, nowMs: Double) -> Bool {
    rec.connected && isProcessAlive(rec.pid)
      && !(rec.updatedAtMs > 0 && (nowMs - rec.updatedAtMs) > staleHostTTLMs)
  }

  static func liveHosts(nowMs: Double = Date().timeIntervalSince1970 * 1000) -> [HostRecord] {
    let prefix = stateDir.standardizedFileURL.path + "/"
    let uid = Darwin.getuid()
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: hostsDir.path) else {
      return []
    }
    return names.filter { $0.hasPrefix("host-") && $0.hasSuffix(".json") }.compactMap {
      name -> HostRecord? in
      let url = hostsDir.appendingPathComponent(name)
      var fst = stat()
      var sst = stat()
      guard Darwin.lstat(url.path, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG, fst.st_uid == uid,
        let rec = readJSON(HostRecord.self, from: url), isHostRecordAlive(rec, nowMs: nowMs)
      else { return nil }
      let sock = URL(fileURLWithPath: rec.socketPath).standardizedFileURL.path
      guard sock.hasPrefix(prefix), Darwin.lstat(sock, &sst) == 0,
        (sst.st_mode & S_IFMT) == S_IFSOCK, sst.st_uid == uid
      else { return nil }
      return HostRecord(
        connected: true, pid: rec.pid, profileDir: rec.profileDir, socketPath: sock,
        updatedAtMs: rec.updatedAtMs, schemaVersion: rec.schemaVersion, extVersion: rec.extVersion)
    }.sorted { $0.updatedAtMs > $1.updatedAtMs }
  }

  static func selectSocketForProfile(_ profileDir: String, from hosts: [HostRecord]) -> String? {
    safeProfileKey(profileDir) == nil
      ? nil : hosts.first(where: { $0.profileDir == profileDir })?.socketPath
  }
  static func socketForProfile(_ profileDir: String) -> String? {
    selectSocketForProfile(profileDir, from: liveHosts())
  }
}

enum UnixSocketClient {
  static let defaultTimeoutSec = 25

  enum SocketError: Error, Equatable {
    case notAvailable, invalidPath, connectFailed, ioFailed, responseTooLarge
  }

  static func sendLine(
    _ line: String, socketPath: String, allowedPrefix: String? = nil,
    timeoutSec: Int = defaultTimeoutSec
  ) -> Result<String, SocketError> {
    let resolved = URL(fileURLWithPath: socketPath).standardizedFileURL.path
    guard resolved.hasPrefix(allowedPrefix ?? (BridgePaths.stateDir.standardizedFileURL.path + "/"))
    else { return .failure(.invalidPath) }
    var st = stat()
    guard Darwin.lstat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK,
      st.st_uid == Darwin.getuid()
    else { return .failure(.notAvailable) }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return .failure(.ioFailed) }
    defer { Darwin.close(fd) }

    var one: Int32 = 1
    var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = resolved.utf8CString
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count <= maxLen else { return .failure(.invalidPath) }
    withUnsafeMutablePointer(to: &addr.sun_path) {
      $0.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
        for i in 0..<bytes.count { dst[i] = bytes[i] }
      }
    }
    let rc = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard rc == 0 else { return .failure(.connectFailed) }

    let payload = Array((line + "\n").utf8)
    var sent = 0
    while sent < payload.count {
      let n = payload.withUnsafeBytes {
        $0.baseAddress.map { Darwin.send(fd, $0.advanced(by: sent), payload.count - sent, 0) } ?? -1
      }
      if n > 0 {
        sent += n
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        return .failure(.ioFailed)
      }
    }
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = Darwin.recv(fd, &buf, buf.count, 0)
      if n > 0 {
        if out.count + n > 256 * 1024 { return .failure(.responseTooLarge) }
        out.append(contentsOf: buf[0..<n])
        if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
      } else if n < 0 && errno == EINTR {
        continue
      } else if n < 0 {
        return .failure(.ioFailed)
      } else {
        break
      }
    }
    return .success(
      String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
  }
}

// MARK: - Chrome-Only Launcher & LaunchAtLogin Helper

enum ChromeLauncher {
  static let chromeBundleIdentifier = "com.google.Chrome"
  static func launchArguments(profileDir: String, urlString: String) -> [String] {
    let dir = SharedConfig.normalizeProfileDir(profileDir)
    return urlString.isEmpty
      ? ["--profile-directory=\(dir)"] : ["--profile-directory=\(dir)", urlString]
  }
  static func locateChromeApplicationURL() -> URL? {
    let fm = FileManager.default
    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleIdentifier),
      fm.fileExists(atPath: u.path)
    {
      return u
    }
    return [
      URL(fileURLWithPath: "/Applications/Google Chrome.app"),
      BridgePaths.resolvedHomeDir.appendingPathComponent("Applications/Google Chrome.app"),
    ].first { fm.fileExists(atPath: $0.path) }
  }
  @MainActor
  static func openInChrome(
    profileDir: String, urlString: String? = nil, presentAlertIfMissing: Bool = true
  ) {
    guard let chromeURL = locateChromeApplicationURL() else {
      if presentAlertIfMissing {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "未检测到 Google Chrome"
        a.informativeText =
          "本工具按 Google Chrome 账号配置（Profile）独立隔离额度，不会调用 Safari 或其他浏览器。请先将 Google Chrome 安装至「应用程序」目录后再试。"
        a.addButton(withTitle: "好")
        a.runModal()
      }
      return
    }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    cfg.createsNewApplicationInstance = true
    cfg.arguments = launchArguments(profileDir: profileDir, urlString: urlString ?? "")
    NSWorkspace.shared.openApplication(at: chromeURL, configuration: cfg) { _, _ in }
  }
}

enum LaunchAtLoginHelper {
  static let label = "com.esmeralda.gemini-usage-menubar"
  static var plistURL: URL {
    BridgePaths.resolvedHomeDir.appendingPathComponent("Library/LaunchAgents/\(label).plist")
  }
  static var configuredExecutablePath: String? {
    guard let d = try? Data(contentsOf: plistURL),
      let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any]
    else { return nil }
    return (p["ProgramArguments"] as? [String])?.first
  }
  static var isInStandardApplicationsFolder: Bool {
    let p = Bundle.main.bundleURL.standardizedFileURL.path
    return p.hasPrefix("/Applications/")
      || p.hasPrefix(
        BridgePaths.resolvedHomeDir.appendingPathComponent("Applications").standardizedFileURL.path
          + "/")
  }
  static var isEnabled: Bool {
    guard let saved = configuredExecutablePath, let cur = Bundle.main.executablePath else {
      return false
    }
    return saved == cur && FileManager.default.isExecutableFile(atPath: saved)
  }
  static func repairPathIfMoved() {
    if FileManager.default.fileExists(atPath: plistURL.path), isInStandardApplicationsFolder,
      let exec = Bundle.main.executablePath, configuredExecutablePath != exec
    {
      try? writeLaunchAgent(executablePath: exec)
    }
  }
  static func writeLaunchAgent(executablePath: String) throws {
    try FileManager.default.createDirectory(
      at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let plist: [String: Any] = [
      "Label": label, "ProgramArguments": [executablePath], "RunAtLoad": true, "KeepAlive": false,
      "ProcessType": "Interactive",
    ]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
      to: plistURL, options: .atomic)
  }
  static func setEnabled(_ enable: Bool) throws {
    if !enable {
      if FileManager.default.fileExists(atPath: plistURL.path) {
        try FileManager.default.removeItem(at: plistURL)
      }
      return
    }
    guard let exec = Bundle.main.executablePath, !exec.isEmpty else {
      throw NSError(domain: label, code: 1, userInfo: [NSLocalizedDescriptionKey: "无法定位应用路径。"])
    }
    try writeLaunchAgent(executablePath: exec)
  }
  static func installToApplicationsAndEnableLogin() throws -> URL {
    let fm = FileManager.default
    let src = Bundle.main.bundleURL.standardizedFileURL
    let name = src.lastPathComponent
    let execName = Bundle.main.executableURL?.lastPathComponent ?? "GeminiUsageMenuBar"
    let cands = [
      URL(fileURLWithPath: "/Applications", isDirectory: true),
      BridgePaths.resolvedHomeDir.appendingPathComponent("Applications", isDirectory: true),
    ]
    guard
      let dir = cands.first(where: {
        try? fm.createDirectory(at: $0, withIntermediateDirectories: true)
        return fm.isWritableFile(atPath: $0.path)
      })
    else {
      throw NSError(
        domain: label, code: 3, userInfo: [NSLocalizedDescriptionKey: "应用程序目录不可写，请手动拖拽安装。"])
    }
    let dst = dir.appendingPathComponent(name, isDirectory: true)
    if dst.standardizedFileURL != src {
      let stg = dir.appendingPathComponent(
        ".\(name).staging-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
      try? fm.removeItem(at: stg)
      try fm.copyItem(at: src, to: stg)
      if fm.fileExists(atPath: dst.path) {
        _ = try fm.replaceItemAt(dst, withItemAt: stg)
      } else {
        try fm.moveItem(at: stg, to: dst)
      }
    }
    try writeLaunchAgent(
      executablePath: dst.appendingPathComponent("Contents/MacOS/\(execName)").path)
    return dst
  }
}
