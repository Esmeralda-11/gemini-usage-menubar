import AppKit
import Darwin
import Foundation
import Security

// MARK: - Semantic Version Comparator (Strict Numeric Segments · Never Lexicographical)

enum SemanticVersion {
  struct Parsed: Comparable, Equatable, Sendable {
    let numbers: [Int]
    let prerelease: String?

    var isStable: Bool { prerelease == nil }
    var canonicalVersionString: String { numbers.map(String.init).joined(separator: ".") }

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
      guard !p.isEmpty else { return nil }
      pre = p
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

  static func isStableRelease(_ raw: String?) -> Bool {
    guard let parsed = parse(raw) else { return false }
    return parsed.isStable
  }

  static func canonicalStableVersion(_ raw: String?) -> String? {
    guard let parsed = parse(raw), parsed.isStable else { return nil }
    return parsed.canonicalVersionString
  }

  static func isNewerStableRelease(_ candidate: String?, than current: String?) -> Bool {
    guard let cand = parse(candidate), cand.isStable, let cur = parse(current) else {
      return false
    }
    return cand > cur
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
  static var updateStateURL: URL { stateDir.appendingPathComponent("update-state.json") }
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

// MARK: - App Update State & Dual-Channel GitHub Checker (Zero Background Polling · Zero-PII)

struct UpdateState: Codable, Sendable, Equatable {
  static let currentSchemaVersion = 5
  static let empty = UpdateState()

  let schemaVersion: Int
  let etag: String?
  let checkedAtMs: Double
  let lastAttemptAtMs: Double
  let latestVersion: String?
  let releaseTag: String?
  let releaseURL: String?
  let releaseSummary: String?
  let dismissedVersion: String?
  let lastError: String?

  init(
    schemaVersion: Int = Self.currentSchemaVersion,
    etag: String? = nil,
    checkedAtMs: Double = 0,
    lastAttemptAtMs: Double = 0,
    latestVersion: String? = nil,
    releaseTag: String? = nil,
    releaseURL: String? = nil,
    releaseSummary: String? = nil,
    dismissedVersion: String? = nil,
    lastError: String? = nil
  ) {
    self.schemaVersion = Self.currentSchemaVersion
    self.etag = AppUpdateChecker.sanitizeETag(etag)
    self.checkedAtMs = (checkedAtMs.isFinite && checkedAtMs > 0) ? checkedAtMs : 0
    self.lastAttemptAtMs = (lastAttemptAtMs.isFinite && lastAttemptAtMs > 0) ? lastAttemptAtMs : 0
    let canonLatest = SemanticVersion.canonicalStableVersion(latestVersion)
    self.latestVersion = canonLatest
    self.releaseTag = AppUpdateChecker.sanitizeReleaseTag(releaseTag)
    if let rawURL = releaseURL {
      self.releaseURL = AppUpdateChecker.validatedReleaseURLString(rawURL)
    } else if canonLatest != nil {
      self.releaseURL = AppUpdateChecker.releasesPageURLString
    } else {
      self.releaseURL = nil
    }
    self.releaseSummary = AppUpdateChecker.sanitizeSingleLineText(releaseSummary, maxLength: 80)
    self.dismissedVersion = SemanticVersion.canonicalStableVersion(dismissedVersion)
    self.lastError = AppUpdateChecker.sanitizeSingleLineText(lastError, maxLength: 120)
  }

  enum CodingKeys: String, CodingKey {
    case schemaVersion, etag, checkedAtMs, lastAttemptAtMs, latestVersion, releaseTag, releaseURL,
      releaseSummary, dismissedVersion, lastError
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      schemaVersion: try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        ?? Self.currentSchemaVersion,
      etag: try c.decodeIfPresent(String.self, forKey: .etag),
      checkedAtMs: try c.decodeIfPresent(Double.self, forKey: .checkedAtMs) ?? 0,
      lastAttemptAtMs: try c.decodeIfPresent(Double.self, forKey: .lastAttemptAtMs) ?? 0,
      latestVersion: try c.decodeIfPresent(String.self, forKey: .latestVersion),
      releaseTag: try c.decodeIfPresent(String.self, forKey: .releaseTag),
      releaseURL: try c.decodeIfPresent(String.self, forKey: .releaseURL),
      releaseSummary: try c.decodeIfPresent(String.self, forKey: .releaseSummary),
      dismissedVersion: try c.decodeIfPresent(String.self, forKey: .dismissedVersion),
      lastError: try c.decodeIfPresent(String.self, forKey: .lastError)
    )
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
    if let etag { try c.encode(etag, forKey: .etag) } else { try c.encodeNil(forKey: .etag) }
    try c.encode(checkedAtMs, forKey: .checkedAtMs)
    try c.encode(lastAttemptAtMs, forKey: .lastAttemptAtMs)
    if let latestVersion {
      try c.encode(latestVersion, forKey: .latestVersion)
    } else {
      try c.encodeNil(forKey: .latestVersion)
    }
    if let releaseTag {
      try c.encode(releaseTag, forKey: .releaseTag)
    } else {
      try c.encodeNil(forKey: .releaseTag)
    }
    if let releaseURL {
      try c.encode(releaseURL, forKey: .releaseURL)
    } else {
      try c.encodeNil(forKey: .releaseURL)
    }
    if let releaseSummary {
      try c.encode(releaseSummary, forKey: .releaseSummary)
    } else {
      try c.encodeNil(forKey: .releaseSummary)
    }
    if let dismissedVersion {
      try c.encode(dismissedVersion, forKey: .dismissedVersion)
    } else {
      try c.encodeNil(forKey: .dismissedVersion)
    }
    if let lastError {
      try c.encode(lastError, forKey: .lastError)
    } else {
      try c.encodeNil(forKey: .lastError)
    }
  }

  func sanitized() -> UpdateState {
    UpdateState(
      schemaVersion: schemaVersion, etag: etag, checkedAtMs: checkedAtMs,
      lastAttemptAtMs: lastAttemptAtMs, latestVersion: latestVersion, releaseTag: releaseTag,
      releaseURL: releaseURL, releaseSummary: releaseSummary, dismissedVersion: dismissedVersion,
      lastError: lastError)
  }

  func isVersionDismissed(_ version: String?) -> Bool {
    guard let dismissedVersion, let version else { return false }
    return SemanticVersion.compare(dismissedVersion, version) == .orderedSame
  }

  func availableNewVersion(currentVersion: String, includeDismissed: Bool = false) -> String? {
    guard let latestVersion,
      SemanticVersion.isNewerStableRelease(latestVersion, than: currentVersion)
    else { return nil }
    if !includeDismissed && isVersionDismissed(latestVersion) { return nil }
    return latestVersion
  }

  func withDismissedVersion(_ version: String?) -> UpdateState {
    UpdateState(
      schemaVersion: schemaVersion, etag: etag, checkedAtMs: checkedAtMs,
      lastAttemptAtMs: lastAttemptAtMs, latestVersion: latestVersion, releaseTag: releaseTag,
      releaseURL: releaseURL, releaseSummary: releaseSummary, dismissedVersion: version,
      lastError: lastError)
  }
}

protocol UpdateHTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionUpdateTransport: UpdateHTTPTransport {
  static let shared = URLSessionUpdateTransport()

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = AppUpdateChecker.requestTimeoutSec
    cfg.timeoutIntervalForResource = AppUpdateChecker.requestTimeoutSec
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.httpShouldSetCookies = false
    cfg.urlCache = nil
    let session = URLSession(configuration: cfg)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (data, http)
  }
}

enum UpdateCheckFailureKind: String, Sendable, Equatable {
  case offline
  case timeout
  case rateLimited
  case serverError
  case httpError
  case invalidPayload
}

enum UpdateCheckOutcome: Sendable, Equatable {
  case skippedCooldown(UpdateState)
  case updateAvailable(
    latestVersion: String, releaseTag: String, releaseURL: URL, releaseSummary: String?,
    state: UpdateState)
  case upToDate(currentVersion: String, state: UpdateState)
  case failed(kind: UpdateCheckFailureKind, message: String, state: UpdateState)
}

enum AppUpdateChecker {
  static let repositoryOwner = "Esmeralda-11"
  static let repositoryName = "gemini-usage-menubar"
  static let repositorySlug = "\(repositoryOwner)/\(repositoryName)"
  static let githubWebHost = ["github", "com"].joined(separator: ".")
  static let githubAPIHost = ["api", "github", "com"].joined(separator: ".")

  private static func buildHTTPSURL(
    host: String, pathSegments: [String], queryItems: [URLQueryItem]? = nil
  ) -> URL {
    var comps = URLComponents()
    comps.scheme = "https"
    comps.host = host
    comps.path = ([""] + pathSegments).joined(separator: "/")
    comps.queryItems = queryItems
    return comps.url!
  }

  static let releasesPageURL: URL = buildHTTPSURL(
    host: githubWebHost, pathSegments: [repositoryOwner, repositoryName, "releases"])
  static let releasesPageURLString: String = releasesPageURL.absoluteString
  static let releasesFeedURL: URL = buildHTTPSURL(
    host: githubWebHost, pathSegments: [repositoryOwner, repositoryName, "releases.atom"])
  static let latestReleaseAPIURL: URL = buildHTTPSURL(
    host: githubAPIHost,
    pathSegments: ["repos", repositoryOwner, repositoryName, "releases", "latest"])
  static let tagsAPIURL: URL = buildHTTPSURL(
    host: githubAPIHost,
    pathSegments: ["repos", repositoryOwner, repositoryName, "tags"],
    queryItems: [URLQueryItem(name: "per_page", value: "20")])

  static let requestTimeoutSec: TimeInterval = 8.0
  static let maxResponseBytes: Int = 1_048_576
  static let successCooldownMs: Double = 24 * 3600 * 1000
  static let failureBackoffMs: Double = 3600 * 1000
  private static let dotPair = String(repeating: ".", count: 2)
  private static let slashPair = String(repeating: "/", count: 2)

  struct GitHubReleasePayload: Decodable, Sendable {
    let tagName: String?
    let name: String?
    let body: String?
    let htmlURL: String?
    let draft: Bool?
    let prerelease: Bool?

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case name
      case body
      case htmlURL = "html_url"
      case draft
      case prerelease
    }
  }

  struct GitHubTagPayload: Decodable, Sendable {
    let name: String
  }

  enum ReleaseParseResult: Sendable, Equatable {
    case stable(version: String, tag: String, urlString: String, summary: String?)
    case ignoredNonStable
    case invalidPayload(String)
  }

  enum TagsParseResult: Sendable, Equatable {
    case stable(version: String, tag: String, urlString: String)
    case noStableTags
    case invalidPayload(String)
  }

  static func sanitizeSingleLineText(_ raw: String?, maxLength: Int) -> String? {
    guard let raw else { return nil }
    let noEmail = ChromeProfileScanner.redactEmail(raw)
    let singleLine =
      noEmail.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
      .joined()
      .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !singleLine.isEmpty else { return nil }
    return String(singleLine.prefix(maxLength))
  }

  static func sanitizeETag(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let cleaned =
      ChromeProfileScanner.redactEmail(raw)
      .unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
      .map(String.init).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned.count <= 160 else { return nil }
    return cleaned
  }

  static func sanitizeReleaseTag(_ raw: String?) -> String? {
    guard let t = sanitizeSingleLineText(raw, maxLength: 64),
      t != ".", !t.contains("/"), !t.contains("\\"), !t.contains(dotPair), !t.contains(" ")
    else { return nil }
    return t
  }

  static func sanitizeReleaseSummary(name: String?, body: String?, tagName: String?, version: String)
    -> String?
  {
    let tagClean = tagName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let vPrefixed = "v\(version)".lowercased()
    let vPlain = version.lowercased()

    if let nameLine = sanitizeSingleLineText(name, maxLength: 80) {
      let low = nameLine.lowercased()
      if low != tagClean && low != vPrefixed && low != vPlain {
        return nameLine
      }
    }
    if let body {
      for rawLine in body.components(separatedBy: .newlines) {
        let stripped =
          rawLine
          .replacingOccurrences(of: #"^[#>*`\-\s]+"#, with: "", options: .regularExpression)
          .replacingOccurrences(of: #"[*`_]"#, with: "", options: .regularExpression)
        if let candidate = sanitizeSingleLineText(stripped, maxLength: 80) {
          let low = candidate.lowercased()
          if low != tagClean && low != vPrefixed && low != vPlain {
            return candidate
          }
        }
      }
    }
    return nil
  }

  static func isValidWhitelistedReleaseURL(_ raw: String?) -> Bool {
    guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
      trimmed.count <= 512, !trimmed.contains("\\"),
      trimmed.range(of: #"%2e|%2f|%5c|%00"#, options: [.regularExpression, .caseInsensitive]) == nil,
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      return false
    }
    while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
    guard let comps = URLComponents(string: trimmed),
      comps.scheme?.lowercased() == "https",
      comps.user == nil,
      comps.password == nil,
      comps.port == nil,
      comps.host?.lowercased() == githubWebHost,
      comps.query == nil,
      comps.fragment == nil
    else {
      return false
    }
    let encodedPath = comps.percentEncodedPath
    guard encodedPath.first == "/", !encodedPath.contains(slashPair) else { return false }
    let rawSegments = encodedPath.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false)
    let decodedSegments = comps.path.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false)
    guard rawSegments.count == decodedSegments.count, (3...5).contains(decodedSegments.count) else {
      return false
    }
    for seg in rawSegments where seg.isEmpty || seg == "." || seg == dotPair { return false }
    for seg in decodedSegments where seg.isEmpty || seg == "." || seg == dotPair { return false }
    guard decodedSegments[0].lowercased() == repositoryOwner.lowercased(),
      decodedSegments[1].lowercased() == repositoryName.lowercased(),
      decodedSegments[2].lowercased() == "releases"
    else {
      return false
    }
    switch decodedSegments.count {
    case 3:
      return comps.url != nil
    case 4:
      return decodedSegments[3].lowercased() == "latest" && comps.url != nil
    case 5:
      return decodedSegments[3].lowercased() == "tag"
        && sanitizeReleaseTag(String(decodedSegments[4])) != nil && comps.url != nil
    default:
      return false
    }
  }

  static func validatedReleaseURL(_ raw: String?) -> URL {
    guard isValidWhitelistedReleaseURL(raw),
      var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
      return releasesPageURL
    }
    while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
    guard let comps = URLComponents(string: trimmed) else { return releasesPageURL }
    let decodedSegments = comps.path.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false
    ).map(String.init)
    var out = URLComponents()
    out.scheme = "https"
    out.host = githubWebHost
    switch decodedSegments.count {
    case 3:
      out.percentEncodedPath = ["", repositoryOwner, repositoryName, "releases"].joined(
        separator: "/")
    case 4 where decodedSegments[3].lowercased() == "latest":
      out.percentEncodedPath = ["", repositoryOwner, repositoryName, "releases", "latest"].joined(
        separator: "/")
    case 5 where decodedSegments[3].lowercased() == "tag":
      guard let cleanTag = sanitizeReleaseTag(decodedSegments[4]) else { return releasesPageURL }
      var allowed = CharacterSet.urlPathAllowed
      allowed.remove(charactersIn: "/")
      guard let encodedTag = cleanTag.addingPercentEncoding(withAllowedCharacters: allowed),
        !encodedTag.isEmpty
      else {
        return releasesPageURL
      }
      out.percentEncodedPath = [
        "", repositoryOwner, repositoryName, "releases", "tag", encodedTag,
      ].joined(separator: "/")
    default:
      return releasesPageURL
    }
    return out.url ?? releasesPageURL
  }

  static func validatedReleaseURLString(_ raw: String?) -> String {
    validatedReleaseURL(raw).absoluteString
  }

  static func releaseTagPageURLString(forTag rawTag: String) -> String {
    guard let tag = sanitizeReleaseTag(rawTag) else { return releasesPageURLString }
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/")
    guard let encoded = tag.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty
    else {
      return releasesPageURLString
    }
    var out = URLComponents()
    out.scheme = "https"
    out.host = githubWebHost
    out.percentEncodedPath = ["", repositoryOwner, repositoryName, "releases", "tag", encoded]
      .joined(separator: "/")
    return validatedReleaseURLString(out.url?.absoluteString)
  }

  static func loadState(from url: URL = BridgePaths.updateStateURL) -> UpdateState {
    BridgePaths.readJSON(UpdateState.self, from: url)?.sanitized() ?? .empty
  }

  @discardableResult
  static func saveState(_ state: UpdateState, to url: URL = BridgePaths.updateStateURL) -> Bool {
    BridgePaths.writeJSON(state.sanitized(), to: url)
  }

  static func shouldAutoCheck(state: UpdateState, nowMs: Double) -> Bool {
    if state.checkedAtMs > 0 && nowMs >= state.checkedAtMs
      && (nowMs - state.checkedAtMs) < successCooldownMs
    {
      return false
    }
    if state.lastAttemptAtMs > 0 && nowMs >= state.lastAttemptAtMs
      && (nowMs - state.lastAttemptAtMs) < failureBackoffMs
    {
      return false
    }
    return true
  }

  enum FeedParseResult: Sendable, Equatable {
    case stable(version: String, tag: String, urlString: String, summary: String?)
    case noStableEntries
    case invalidPayload(String)
  }

  private struct AtomEntry {
    var id: String = ""
    var title: String = ""
    var linkHref: String? = nil
    var contentHTML: String = ""
  }

  private final class ReleasesAtomXMLDelegate: NSObject, XMLParserDelegate {
    var sawFeedRoot = false
    var entries: [AtomEntry] = []
    private var currentEntry: AtomEntry? = nil
    private var entryChildDepth = 0
    private var currentElement: String? = nil
    private var buffer: String = ""

    func parser(
      _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
      qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
      let tag = elementName.lowercased()
      if tag == "feed" && currentEntry == nil {
        sawFeedRoot = true
        return
      }
      if tag == "entry" && currentEntry == nil {
        currentEntry = AtomEntry()
        entryChildDepth = 0
        currentElement = nil
        buffer = ""
        return
      }
      guard currentEntry != nil else { return }
      entryChildDepth += 1
      guard entryChildDepth == 1 else { return }
      if tag == "link" {
        let rel = attributeDict["rel"]?.lowercased()
        if let href = attributeDict["href"], !href.isEmpty {
          if rel == nil || rel == "alternate" || href.contains("/releases/tag/") {
            if currentEntry?.linkHref == nil || href.contains("/releases/tag/") {
              currentEntry?.linkHref = href
            }
          }
        }
        return
      }
      if tag == "id" || tag == "title" || tag == "content" {
        currentElement = tag
        buffer = ""
      } else {
        currentElement = nil
        buffer = ""
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      guard currentEntry != nil, entryChildDepth == 1, currentElement != nil else { return }
      buffer.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
      guard currentEntry != nil, entryChildDepth == 1, currentElement != nil,
        let s = String(data: CDATABlock, encoding: .utf8)
      else { return }
      buffer.append(s)
    }

    func parser(
      _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      let tag = elementName.lowercased()
      guard currentEntry != nil else { return }
      if tag == "entry" && entryChildDepth == 0 {
        if let entry = currentEntry { entries.append(entry) }
        currentEntry = nil
        currentElement = nil
        buffer = ""
        return
      }
      if entryChildDepth == 1, let active = currentElement, active == tag {
        switch active {
        case "id": currentEntry?.id.append(buffer)
        case "title": currentEntry?.title.append(buffer)
        case "content": currentEntry?.contentHTML.append(buffer)
        default: break
        }
        currentElement = nil
        buffer = ""
      }
      if entryChildDepth > 0 { entryChildDepth -= 1 }
    }
  }

  private static func stripHTMLToPlainText(_ html: String) -> String {
    guard !html.isEmpty else { return "" }
    var text =
      html
      .replacingOccurrences(
        of: #"</(p|div|li|br|h[1-6])>"#, with: "\n",
        options: [.regularExpression, .caseInsensitive]
      )
      .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
      .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
    // Decode &amp; last so double-encoded entities like &amp;lt; do not unescape into raw <
    let entities: [(String, String)] = [
      ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#34;", "\""), ("&#39;", "'"),
      ("&#x27;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"),
      ("&amp;", "&"),
    ]
    for (ent, rep) in entities { text = text.replacingOccurrences(of: ent, with: rep) }
    return text
  }

  private static func extractTagFromAtomEntry(_ entry: AtomEntry) -> String? {
    if let href = entry.linkHref, isValidWhitelistedReleaseURL(href),
      let comps = URLComponents(string: href.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      let segs = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
      if segs.count >= 5, segs[2].lowercased() == "releases", segs[3].lowercased() == "tag" {
        let candidate = segs[4]
        if let clean = sanitizeReleaseTag(candidate) { return clean }
      }
    }
    let idTrim = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
    if let slash = idTrim.lastIndex(of: "/") {
      let tail = String(idTrim[idTrim.index(after: slash)...])
      if let clean = sanitizeReleaseTag(tail) { return clean }
    }
    if let clean = sanitizeReleaseTag(entry.title) { return clean }
    return nil
  }

  static func parseReleasesFeedData(_ data: Data) -> FeedParseResult {
    guard !data.isEmpty else { return .invalidPayload("远端版本源内容为空") }
    guard data.count <= maxResponseBytes else { return .invalidPayload("远端版本源体积超限") }
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = false
    parser.shouldReportNamespacePrefixes = false
    parser.shouldResolveExternalEntities = false
    let delegate = ReleasesAtomXMLDelegate()
    parser.delegate = delegate
    guard parser.parse(), delegate.sawFeedRoot else {
      return .invalidPayload("远端版本源 XML 格式异常")
    }
    var best: (parsed: SemanticVersion.Parsed, tag: String, urlString: String, summary: String?)? =
      nil
    var sawAnyValidSemver = false
    for entry in delegate.entries {
      guard let rawTag = extractTagFromAtomEntry(entry),
        let parsed = SemanticVersion.parse(rawTag)
      else { continue }
      sawAnyValidSemver = true
      guard parsed.isStable else { continue }
      let canonVer = parsed.canonicalVersionString
      let candidateURL: String
      if let href = entry.linkHref, isValidWhitelistedReleaseURL(href) {
        candidateURL = validatedReleaseURLString(href)
      } else {
        candidateURL = releaseTagPageURLString(forTag: rawTag)
      }
      let plainBody = stripHTMLToPlainText(entry.contentHTML)
      let summary = sanitizeReleaseSummary(
        name: entry.title, body: plainBody, tagName: rawTag, version: canonVer)
      if let curBest = best {
        if parsed > curBest.parsed {
          best = (parsed, rawTag, candidateURL, summary)
        }
      } else {
        best = (parsed, rawTag, candidateURL, summary)
      }
    }
    if let best {
      return .stable(
        version: best.parsed.canonicalVersionString,
        tag: best.tag,
        urlString: best.urlString,
        summary: best.summary
      )
    }
    if !delegate.entries.isEmpty && !sawAnyValidSemver {
      return .invalidPayload("远端版本源缺少有效语义版本号")
    }
    return .noStableEntries
  }

  static func makeFeedRequest(url: URL = releasesFeedURL, appVersion: String, etag: String?)
    -> URLRequest
  {
    var req = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeoutSec)
    req.httpMethod = "GET"
    req.setValue("application/atom+xml, application/xml;q=0.9", forHTTPHeaderField: "Accept")
    let cleanVer = SemanticVersion.parse(appVersion)?.canonicalVersionString ?? "5.2.0"
    req.setValue("GeminiUsageMenuBar/\(cleanVer)", forHTTPHeaderField: "User-Agent")
    if let cleanETag = sanitizeETag(etag) {
      req.setValue(cleanETag, forHTTPHeaderField: "If-None-Match")
    }
    return req
  }

  static func makeAPIRequest(url: URL, appVersion: String, etag: String?) -> URLRequest {
    var req = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeoutSec)
    req.httpMethod = "GET"
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let cleanVer = SemanticVersion.parse(appVersion)?.canonicalVersionString ?? "5.2.0"
    req.setValue("GeminiUsageMenuBar/\(cleanVer)", forHTTPHeaderField: "User-Agent")
    if let cleanETag = sanitizeETag(etag) {
      req.setValue(cleanETag, forHTTPHeaderField: "If-None-Match")
    }
    return req
  }

  static func parseLatestReleaseData(_ data: Data) -> ReleaseParseResult {
    guard data.count <= maxResponseBytes else { return .invalidPayload("远端 Release 数据体积超限") }
    guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
      return .invalidPayload("远端 Release 数据格式异常")
    }
    if payload.draft == true || payload.prerelease == true {
      return .ignoredNonStable
    }
    guard let rawTag = payload.tagName?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawTag.isEmpty,
      let parsed = SemanticVersion.parse(rawTag)
    else {
      return .invalidPayload("远端 Release 缺少有效语义版本号")
    }
    guard parsed.isStable else {
      return .ignoredNonStable
    }
    let canonVer = parsed.canonicalVersionString
    let safeTag = sanitizeReleaseTag(rawTag) ?? "v\(canonVer)"
    let safeURL = validatedReleaseURLString(
      payload.htmlURL ?? releaseTagPageURLString(forTag: safeTag))
    let summary = sanitizeReleaseSummary(
      name: payload.name, body: payload.body, tagName: safeTag, version: canonVer)
    return .stable(version: canonVer, tag: safeTag, urlString: safeURL, summary: summary)
  }

  static func parseTagsData(_ data: Data) -> TagsParseResult {
    guard data.count <= maxResponseBytes else { return .invalidPayload("远端 Tags 数据体积超限") }
    guard let tags = try? JSONDecoder().decode([GitHubTagPayload].self, from: data) else {
      return .invalidPayload("远端 Tags 数据格式异常")
    }
    var best: (parsed: SemanticVersion.Parsed, rawTag: String)? = nil
    var sawAnyValidSemver = false
    for entry in tags {
      let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let parsed = SemanticVersion.parse(trimmed) else { continue }
      sawAnyValidSemver = true
      guard parsed.isStable, let safeTag = sanitizeReleaseTag(trimmed) else { continue }
      if let curBest = best {
        if parsed > curBest.parsed { best = (parsed, safeTag) }
      } else {
        best = (parsed, safeTag)
      }
    }
    if let best {
      let canonVer = best.parsed.canonicalVersionString
      let safeURL = releaseTagPageURLString(forTag: best.rawTag)
      return .stable(version: canonVer, tag: best.rawTag, urlString: safeURL)
    }
    if !tags.isEmpty && !sawAnyValidSemver {
      return .invalidPayload("远端未找到有效语义版本标签")
    }
    return .noStableTags
  }

  private static func extractETag(from response: HTTPURLResponse) -> String? {
    for (k, v) in response.allHeaderFields {
      if String(describing: k).lowercased() == "etag" {
        return sanitizeETag(String(describing: v))
      }
    }
    return nil
  }

  static func classifyNetworkError(_ error: Error) -> (
    kind: UpdateCheckFailureKind, shortText: String, alertMessage: String
  ) {
    if let urlErr = error as? URLError {
      switch urlErr.code {
      case .timedOut:
        return (
          .timeout, "连接 GitHub 请求超时",
          "连接 GitHub 请求超时（8 秒），请稍后重试，或直接打开 Releases 页面查看最新版本。"
        )
      case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
        return (
          .offline, "网络不可用，无法连接 GitHub",
          "当前网络不可用或无法连接 GitHub，请检查网络连接后重试。"
        )
      default:
        return (
          .offline, "网络连接异常（\(urlErr.code.rawValue)）",
          "连接 GitHub 时发生网络异常，请检查网络环境后重试，或直接打开 Releases 页面查看。"
        )
      }
    }
    return (
      .offline, "网络连接异常",
      "连接 GitHub 时发生网络异常，请稍后重试，或直接打开 Releases 页面查看。"
    )
  }

  static func classifyHTTPStatus(_ statusCode: Int) -> (
    kind: UpdateCheckFailureKind, shortText: String, alertMessage: String
  ) {
    if statusCode == 403 || statusCode == 429 {
      return (
        .rateLimited, "GitHub 接口限流（HTTP \(statusCode)）",
        "GitHub 接口当前触发访问限流（HTTP \(statusCode)），请稍后再试，或直接打开 Releases 页面查看最新版本。"
      )
    }
    if (500...599).contains(statusCode) {
      return (
        .serverError, "GitHub 服务暂时不可用（HTTP \(statusCode)）",
        "GitHub 服务暂时不可用（HTTP \(statusCode)），请稍后再试，或直接打开 Releases 页面查看。"
      )
    }
    return (
      .httpError, "GitHub 接口异常（HTTP \(statusCode)）",
      "GitHub 接口返回异常状态（HTTP \(statusCode)），无法确认最新版本，可直接打开 Releases 页面查看。"
    )
  }

  static func evaluateOutcome(state: UpdateState, currentVersion: String) -> UpdateCheckOutcome {
    if let latest = state.latestVersion,
      SemanticVersion.isNewerStableRelease(latest, than: currentVersion)
    {
      return .updateAvailable(
        latestVersion: latest,
        releaseTag: state.releaseTag ?? "v\(latest)",
        releaseURL: validatedReleaseURL(state.releaseURL),
        releaseSummary: state.releaseSummary,
        state: state
      )
    }
    let cleanCur = SemanticVersion.parse(currentVersion)?.canonicalVersionString ?? currentVersion
    return .upToDate(currentVersion: cleanCur, state: state)
  }

  static func mergeDismissedVersion(current: String?, incoming: String?) -> String? {
    let cur = SemanticVersion.canonicalStableVersion(current)
    let inc = SemanticVersion.canonicalStableVersion(incoming)
    switch (cur, inc) {
    case (let c?, let i?):
      return SemanticVersion.compare(c, i) == .orderedDescending ? c : i
    case (let c?, nil):
      return c
    case (nil, let i?):
      return i
    case (nil, nil):
      return nil
    }
  }

  private static func latestDismissedVersionOnDisk(fallback: String?, stateURL: URL) -> String? {
    let disk = loadState(from: stateURL).dismissedVersion
    return mergeDismissedVersion(current: disk, incoming: fallback)
  }

  private static func persistFailure(
    prev: UpdateState, nowMs: Double, kind: UpdateCheckFailureKind, shortText: String,
    alertMessage: String, stateURL: URL
  ) -> UpdateCheckOutcome {
    let dismissed = latestDismissedVersionOnDisk(fallback: prev.dismissedVersion, stateURL: stateURL)
    let failedState = UpdateState(
      schemaVersion: UpdateState.currentSchemaVersion,
      etag: prev.etag,
      checkedAtMs: prev.checkedAtMs,
      lastAttemptAtMs: nowMs,
      latestVersion: prev.latestVersion,
      releaseTag: prev.releaseTag,
      releaseURL: prev.releaseURL,
      releaseSummary: prev.releaseSummary,
      dismissedVersion: dismissed,
      lastError: shortText
    ).sanitized()
    saveState(failedState, to: stateURL)
    return .failed(kind: kind, message: alertMessage, state: failedState)
  }

  private static func performAPIFallbackCheck(
    prev: UpdateState,
    currentVersion: String,
    nowMs: Double,
    stateURL: URL,
    transport: any UpdateHTTPTransport,
    primaryFailure: (kind: UpdateCheckFailureKind, shortText: String, alertMessage: String)?
  ) async -> UpdateCheckOutcome {
    let releaseReq = makeAPIRequest(
      url: latestReleaseAPIURL, appVersion: currentVersion, etag: nil)
    let releaseData: Data
    let releaseResp: HTTPURLResponse
    do {
      (releaseData, releaseResp) = try await transport.send(releaseReq)
    } catch {
      let info = primaryFailure ?? classifyNetworkError(error)
      return persistFailure(
        prev: prev, nowMs: nowMs, kind: info.kind, shortText: info.shortText,
        alertMessage: info.alertMessage, stateURL: stateURL)
    }

    switch releaseResp.statusCode {
    case 200:
      switch parseLatestReleaseData(releaseData) {
      case .stable(let ver, let tag, let urlStr, let summary):
        let dismissed = latestDismissedVersionOnDisk(
          fallback: prev.dismissedVersion, stateURL: stateURL)
        let next = UpdateState(
          schemaVersion: UpdateState.currentSchemaVersion,
          etag: nil,
          checkedAtMs: nowMs,
          lastAttemptAtMs: nowMs,
          latestVersion: ver,
          releaseTag: tag,
          releaseURL: urlStr,
          releaseSummary: summary,
          dismissedVersion: dismissed,
          lastError: nil
        ).sanitized()
        saveState(next, to: stateURL)
        return evaluateOutcome(state: next, currentVersion: currentVersion)

      case .ignoredNonStable:
        let dismissed = latestDismissedVersionOnDisk(
          fallback: prev.dismissedVersion, stateURL: stateURL)
        let next = UpdateState(
          schemaVersion: UpdateState.currentSchemaVersion,
          etag: nil,
          checkedAtMs: nowMs,
          lastAttemptAtMs: nowMs,
          latestVersion: nil,
          releaseTag: nil,
          releaseURL: nil,
          releaseSummary: nil,
          dismissedVersion: dismissed,
          lastError: nil
        ).sanitized()
        saveState(next, to: stateURL)
        return evaluateOutcome(state: next, currentVersion: currentVersion)

      case .invalidPayload(let shortErr):
        return persistFailure(
          prev: prev, nowMs: nowMs, kind: .invalidPayload, shortText: shortErr,
          alertMessage: "远端返回的版本数据格式异常，无法确认最新版本，可直接打开 Releases 页面查看。",
          stateURL: stateURL)
      }

    case 404:
      let tagsReq = makeAPIRequest(url: tagsAPIURL, appVersion: currentVersion, etag: nil)
      let tagsData: Data
      let tagsResp: HTTPURLResponse
      do {
        (tagsData, tagsResp) = try await transport.send(tagsReq)
      } catch {
        let info = primaryFailure ?? classifyNetworkError(error)
        return persistFailure(
          prev: prev, nowMs: nowMs, kind: info.kind, shortText: info.shortText,
          alertMessage: info.alertMessage, stateURL: stateURL)
      }

      switch tagsResp.statusCode {
      case 200:
        switch parseTagsData(tagsData) {
        case .stable(let ver, let tag, let urlStr):
          let dismissed = latestDismissedVersionOnDisk(
            fallback: prev.dismissedVersion, stateURL: stateURL)
          let next = UpdateState(
            schemaVersion: UpdateState.currentSchemaVersion,
            etag: nil,
            checkedAtMs: nowMs,
            lastAttemptAtMs: nowMs,
            latestVersion: ver,
            releaseTag: tag,
            releaseURL: urlStr,
            releaseSummary: nil,
            dismissedVersion: dismissed,
            lastError: nil
          ).sanitized()
          saveState(next, to: stateURL)
          return evaluateOutcome(state: next, currentVersion: currentVersion)

        case .noStableTags:
          let dismissed = latestDismissedVersionOnDisk(
            fallback: prev.dismissedVersion, stateURL: stateURL)
          let next = UpdateState(
            schemaVersion: UpdateState.currentSchemaVersion,
            etag: nil,
            checkedAtMs: nowMs,
            lastAttemptAtMs: nowMs,
            latestVersion: nil,
            releaseTag: nil,
            releaseURL: nil,
            releaseSummary: nil,
            dismissedVersion: dismissed,
            lastError: nil
          ).sanitized()
          saveState(next, to: stateURL)
          return evaluateOutcome(state: next, currentVersion: currentVersion)

        case .invalidPayload(let shortErr):
          return persistFailure(
            prev: prev, nowMs: nowMs, kind: .invalidPayload, shortText: shortErr,
            alertMessage: "远端返回的版本标签数据异常，无法确认最新版本，可直接打开 Releases 页面查看。",
            stateURL: stateURL)
        }

      default:
        let info = primaryFailure ?? classifyHTTPStatus(tagsResp.statusCode)
        return persistFailure(
          prev: prev, nowMs: nowMs, kind: info.kind, shortText: info.shortText,
          alertMessage: info.alertMessage, stateURL: stateURL)
      }

    default:
      let info = primaryFailure ?? classifyHTTPStatus(releaseResp.statusCode)
      return persistFailure(
        prev: prev, nowMs: nowMs, kind: info.kind, shortText: info.shortText,
        alertMessage: info.alertMessage, stateURL: stateURL)
    }
  }

  static func performCheck(
    currentVersion: String,
    manual: Bool,
    nowMs: Double = Date().timeIntervalSince1970 * 1000,
    stateURL: URL = BridgePaths.updateStateURL,
    transport: any UpdateHTTPTransport = URLSessionUpdateTransport.shared
  ) async -> UpdateCheckOutcome {
    let prev = loadState(from: stateURL)
    if !manual && !shouldAutoCheck(state: prev, nowMs: nowMs) {
      return .skippedCooldown(prev)
    }

    // Primary channel: rate-limit-free GitHub Releases Atom Feed (covers Releases & Tags + ETag 304)
    let feedReq = makeFeedRequest(appVersion: currentVersion, etag: prev.etag)
    let feedData: Data
    let feedResp: HTTPURLResponse
    do {
      (feedData, feedResp) = try await transport.send(feedReq)
    } catch {
      let info = classifyNetworkError(error)
      return persistFailure(
        prev: prev, nowMs: nowMs, kind: info.kind, shortText: info.shortText,
        alertMessage: info.alertMessage, stateURL: stateURL)
    }

    switch feedResp.statusCode {
    case 304 where prev.etag != nil && prev.checkedAtMs > 0:
      let dismissed = latestDismissedVersionOnDisk(
        fallback: prev.dismissedVersion, stateURL: stateURL)
      let renewed = UpdateState(
        schemaVersion: UpdateState.currentSchemaVersion,
        etag: extractETag(from: feedResp) ?? prev.etag,
        checkedAtMs: nowMs,
        lastAttemptAtMs: nowMs,
        latestVersion: prev.latestVersion,
        releaseTag: prev.releaseTag,
        releaseURL: prev.releaseURL,
        releaseSummary: prev.releaseSummary,
        dismissedVersion: dismissed,
        lastError: nil
      ).sanitized()
      saveState(renewed, to: stateURL)
      return evaluateOutcome(state: renewed, currentVersion: currentVersion)

    case 200:
      let feedETag = extractETag(from: feedResp)
      switch parseReleasesFeedData(feedData) {
      case .stable(let ver, let tag, let urlStr, let summary):
        let dismissed = latestDismissedVersionOnDisk(
          fallback: prev.dismissedVersion, stateURL: stateURL)
        let next = UpdateState(
          schemaVersion: UpdateState.currentSchemaVersion,
          etag: feedETag,
          checkedAtMs: nowMs,
          lastAttemptAtMs: nowMs,
          latestVersion: ver,
          releaseTag: tag,
          releaseURL: urlStr,
          releaseSummary: summary,
          dismissedVersion: dismissed,
          lastError: nil
        ).sanitized()
        saveState(next, to: stateURL)
        return evaluateOutcome(state: next, currentVersion: currentVersion)

      case .noStableEntries:
        let dismissed = latestDismissedVersionOnDisk(
          fallback: prev.dismissedVersion, stateURL: stateURL)
        let next = UpdateState(
          schemaVersion: UpdateState.currentSchemaVersion,
          etag: feedETag,
          checkedAtMs: nowMs,
          lastAttemptAtMs: nowMs,
          latestVersion: nil,
          releaseTag: nil,
          releaseURL: nil,
          releaseSummary: nil,
          dismissedVersion: dismissed,
          lastError: nil
        ).sanitized()
        saveState(next, to: stateURL)
        return evaluateOutcome(state: next, currentVersion: currentVersion)

      case .invalidPayload(let shortErr):
        return await performAPIFallbackCheck(
          prev: prev, currentVersion: currentVersion, nowMs: nowMs, stateURL: stateURL,
          transport: transport,
          primaryFailure: (
            .invalidPayload, shortErr,
            "远端返回的版本数据格式异常，无法确认最新版本，可直接打开 Releases 页面查看。"
          ))
      }

    default:
      let primaryInfo = classifyHTTPStatus(feedResp.statusCode)
      return await performAPIFallbackCheck(
        prev: prev, currentVersion: currentVersion, nowMs: nowMs, stateURL: stateURL,
        transport: transport, primaryFailure: primaryInfo)
    }
  }
}
