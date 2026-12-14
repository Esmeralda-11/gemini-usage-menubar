import Darwin
import Foundation

#if DEV_TOOLS
// MARK: - Comprehensive Pure-Swift Self-Tests + Live Subprocess NativeHost E2E (--self-test · v5.2.0)

@MainActor
func runSwiftSelfTests() {
  let now = Date().timeIntervalSince1970 * 1000
  let fm = FileManager.default
  let myPid = ProcessInfo.processInfo.processIdentifier
  let shortTag = String(UUID().uuidString.lowercased().prefix(8))
  let tmpBase =
    fm.isWritableFile(atPath: "/tmp")
    ? URL(fileURLWithPath: "/tmp", isDirectory: true) : fm.temporaryDirectory
  let tempRoot = tmpBase.appendingPathComponent("gum-\(myPid)-\(shortTag)", isDirectory: true)
  let mockStateDir = tempRoot.appendingPathComponent("s", isDirectory: true)
  let mockChromeDir = tempRoot.appendingPathComponent("c", isDirectory: true)
  try? fm.createDirectory(at: mockStateDir, withIntermediateDirectories: true)
  try? fm.createDirectory(at: mockChromeDir, withIntermediateDirectories: true)

  let prevStateDir = BridgePaths.customStateDir
  BridgePaths.customStateDir = mockStateDir
  defer {
    BridgePaths.customStateDir = prevStateDir
    try? fm.removeItem(at: tempRoot)
  }

  // 1. Unified Swift normalization single-source-of-truth & privacy redaction invariants
  let dupSnap = UsageSnapshot(
    schemaVersion: 3, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
    cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
    items: [
      QuotaItem(
        windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used",
        resetText: "重置时间：15:42 user@example.com", resetAtMs: now + 3 * 3600_000),
      QuotaItem(
        windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used",
        resetText: "重置时间：15:42 user@example.com", resetAtMs: now + 3 * 3600_000),
    ],
    summaryLines: ["发起新对话"], errorCode: nil, errorText: "错误 a@b.co", source: "silent_tab"
  ).sanitized(nowMs: now)
  precondition(
    dupSnap.items.count == 1 && dupSnap.items[0].canonicalKind == "current",
    "Expected legacy <6h row to repair to current")
  precondition(
    !dupSnap.items[0].resetText.contains("@") && !(dupSnap.errorText ?? "").contains("@"),
    "Expected strict email redaction")
  precondition(dupSnap.summaryLines.isEmpty, "Expected summaryLines stripped when items exist")

  // Migrated T06: non-explicit identical weekly <6h -> deduplicated & repaired to current
  let nonExplicitDup = QuotaItem.normalizeItems(
    [
      QuotaItem(
        windowKind: "weekly", percent: 3, valueKind: "used", resetText: "重置时间：15:42",
        resetAtMs: now + 3 * 3600_000, headingExplicit: false),
      QuotaItem(
        windowKind: "weekly", percent: 3, valueKind: "used", resetText: "重置时间：15:42",
        resetAtMs: now + 3 * 3600_000, headingExplicit: false),
    ],
    refMs: now
  )
  precondition(
    nonExplicitDup.count == 1 && nonExplicitDup[0].canonicalKind == "current"
      && nonExplicitDup[0].label == "当前用量")

  // Migrated T07: explicit single "每周用量" card in final 3h MUST stay weekly across wire & disk round-trip
  let explicitWeeklyWire = QuotaItem.normalizeItems(
    [
      QuotaItem(
        windowKind: "weekly", label: "", percent: 85, valueKind: "used",
        resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000, headingExplicit: true)
    ],
    refMs: now
  )
  precondition(
    explicitWeeklyWire.count == 1 && explicitWeeklyWire[0].canonicalKind == "weekly"
      && explicitWeeklyWire[0].label == "每周用量",
    "Explicit single weekly card in last 3h must NOT be rewritten to current")
  let persistedWeeklyData = try! JSONEncoder().encode(
    UsageSnapshot(
      schemaVersion: 5, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: explicitWeeklyWire,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"))
  let reloadedWeekly = try! JSONDecoder().decode(UsageSnapshot.self, from: persistedWeeklyData)
    .sanitized(nowMs: now)
  precondition(
    reloadedWeekly.items.count == 1 && reloadedWeekly.items[0].canonicalKind == "weekly",
    "Persisted v5 single weekly card in last 3h must remain weekly on reload")
  let encodedQuotaJSON =
    String(data: try! JSONEncoder().encode(explicitWeeklyWire[0]), encoding: .utf8) ?? ""
  precondition(
    !encodedQuotaJSON.contains("headingExplicit"),
    "On-disk QuotaItem schema must not leak transient wire flag headingExplicit")

  // Multi-day marker detection (bilingual dates, weekdays, day counts vs single-day clock/hours)
  for multi in [
    "重置时间：12月9日2:42", "5 月 10 日重置", "Resets Dec 9", "Resets December 10, 6:00 AM",
    "周一 06:00 重置", "星期日 06:00", "周天 08:00", "Resets Thu, 6:00 AM", "Resets Monday",
    "2 天后重置", "Resets in 3 days", "in 2d 4h",
  ] {
    precondition(
      QuotaItem.hasMultiDayResetMarker(multi), "Expected multi-day marker match for: \(multi)")
  }
  for singleDay in ["重置时间：15:42", "3 小时 15 分后重置", "Resets at 3:42 PM", "明天 03:00 重置"] {
    precondition(
      !QuotaItem.hasMultiDayResetMarker(singleDay),
      "Expected NO multi-day marker for single-day text: \(singleDay)")
  }

  // Dual-weekly conflict & >2 items cap + English label standardization
  let conflictSnap = UsageSnapshot(
    schemaVersion: 5, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
    cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
    items: [
      QuotaItem(
        windowKind: "weekly", label: "Weekly limit", percent: 20, valueKind: "used",
        resetText: "周一 06:00 重置", resetAtMs: now + 4 * 86400_000),
      QuotaItem(
        windowKind: "weekly", label: "Weekly usage", percent: 3, valueKind: "used",
        resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
      QuotaItem(
        windowKind: "current", label: "Current usage", percent: 99, valueKind: "used",
        resetText: "重置时间：18:00", resetAtMs: now + 5 * 3600_000),
    ],
    summaryLines: ["不应保留"], errorCode: nil, errorText: nil, source: "silent_tab"
  ).sanitized(nowMs: now)
  precondition(conflictSnap.items.count == 2, "Expected <= 2 items")
  precondition(
    conflictSnap.items[0].canonicalKind == "current" && conflictSnap.items[0].percent == 3
      && conflictSnap.items[0].label == "当前用量",
    "Shorter reset must be current with standardized Chinese label")
  precondition(
    conflictSnap.items[1].canonicalKind == "weekly" && conflictSnap.items[1].percent == 20
      && conflictSnap.items[1].label == "每周用量",
    "Longer reset must be weekly with standardized Chinese label")
  precondition(Set(conflictSnap.items.map(\.id)).count == 2 && conflictSnap.summaryLines.isEmpty)

  // Close-reset (<=30m) & nil-reset scoring edge cases from JS parity
  let closeResetScored = QuotaItem.normalizeItems(
    [
      QuotaItem(
        windowKind: nil, label: "", percent: 72, valueKind: "used",
        resetText: "周一 05:50 重置", resetAtMs: now + 230 * 60_000, headingExplicit: false),
      QuotaItem(
        windowKind: nil, label: "", percent: 14, valueKind: "used",
        resetText: "重置时间：05:55", resetAtMs: now + 235 * 60_000, headingExplicit: false),
    ],
    refMs: now
  )
  precondition(
    closeResetScored.count == 2 && closeResetScored[0].canonicalKind == "current"
      && closeResetScored[0].percent == 14 && closeResetScored[1].canonicalKind == "weekly"
      && closeResetScored[1].percent == 72,
    "<=30m close reset must fall back to multi-day marker scoring")

  let nilResetScored = QuotaItem.normalizeItems(
    [
      QuotaItem(
        windowKind: "weekly", label: "", percent: 64, valueKind: "used",
        resetText: "周四 06:00 重置", resetAtMs: now + 3 * 86400_000, headingExplicit: true),
      QuotaItem(
        windowKind: nil, label: "", percent: 11, valueKind: "used", resetText: "",
        resetAtMs: nil, headingExplicit: false),
    ],
    refMs: now
  )
  precondition(
    nilResetScored.count == 2 && nilResetScored[0].canonicalKind == "current"
      && nilResetScored[0].percent == 11 && nilResetScored[1].canonicalKind == "weekly"
      && nilResetScored[1].percent == 64,
    "Missing resetAtMs on headingless card must not steal weekly from explicit weekly card")

  // Three-entry zero-metric duplicate: [current 0%, weekly 0%, current 0%] -> exactly 2 distinct cards
  let zeroTriplet = QuotaItem.normalizeItems(
    [
      QuotaItem(
        windowKind: "current", percent: 0, valueKind: "used", resetText: "", resetAtMs: nil,
        headingExplicit: true),
      QuotaItem(
        windowKind: "weekly", percent: 0, valueKind: "used", resetText: "", resetAtMs: nil,
        headingExplicit: true),
      QuotaItem(
        windowKind: "current", percent: 0, valueKind: "used", resetText: "", resetAtMs: nil,
        headingExplicit: true),
    ],
    refMs: now
  )
  precondition(
    zeroTriplet.count == 2 && zeroTriplet[0].canonicalKind == "current"
      && zeroTriplet[1].canonicalKind == "weekly",
    "Identical 0% current/weekly pair with repeated current card must deduplicate to 2 distinct cards"
  )

  let cdText = TimeFormatterHelper.countdownText(
    item: QuotaItem(
      windowKind: "current", label: "当前用量", percent: 10, valueKind: "used", resetText: "",
      resetAtMs: now + 7205_000),
    nowMs: now, isRefreshing: false
  )
  precondition(cdText.hasPrefix("2 小时后重置"), "Unexpected countdown: \(cdText)")

  // 1b. SemanticVersion comparison, HostRecord extVersion backward compatibility & timing invariants
  precondition(SemanticVersion.isOlder("5.0.0", than: "5.1.0"))
  precondition(!SemanticVersion.isOlder("5.10.0", than: "5.2.0"))
  precondition(SemanticVersion.compare("5.10.0", "5.2.0") == .orderedDescending)
  precondition(SemanticVersion.compare("5.1", "5.1.0") == .orderedSame)
  precondition(SemanticVersion.isOlder("5.1.0-beta.1", than: "5.1.0"))
  precondition(!SemanticVersion.isOlder("5.1.0", than: "5.1.0"))
  precondition(!SemanticVersion.isOlder(nil, than: "5.1.0"))
  precondition(!SemanticVersion.isOlder("", than: "5.1.0"))
  precondition(SemanticVersion.compare("invalid", "5.1.0") == nil)

  // Legacy HostRecord JSON missing extVersion must decode without error
  let legacyHostJSON =
    #"{"connected":true,"pid":\#(myPid),"profileDir":"Default","socketPath":"/tmp/b.sock","updatedAtMs":\#(now),"schemaVersion":5}"#
    .data(using: .utf8)!
  guard let legacyHostRec = try? JSONDecoder().decode(HostRecord.self, from: legacyHostJSON) else {
    preconditionFailure("Legacy HostRecord without extVersion must decode cleanly")
  }
  precondition(legacyHostRec.extVersion == nil && legacyHostRec.profileDir == "Default")
  let v51HostRec = HostRecord(
    connected: true, pid: myPid, profileDir: "Default", socketPath: "/tmp/b.sock",
    updatedAtMs: now, extVersion: "5.1.0 a@b.co")
  precondition(v51HostRec.extVersion == "5.1.0")

  // Timing & timeout gradient invariants:
  // heartbeat 60s -> staleHostTTL 180s (3x); pollTab (15s/17s) < inFlight (22s) < socket (25s)
  precondition(NativeHost.heartbeatMs == 60_000, "Expected 60s heartbeat")
  precondition(
    BridgePaths.staleHostTTLMs == 180_000
      && NativeHost.staleHostTTLMs == BridgePaths.staleHostTTLMs
      && BridgePaths.staleHostTTLMs == Double(NativeHost.heartbeatMs * 3),
    "Expected unified 180s staleHostTTLMs (3x heartbeat)")
  precondition(
    15_000 < NativeHost.inFlightTimeoutMs && 17_000 < NativeHost.inFlightTimeoutMs
      && NativeHost.inFlightTimeoutMs == 22_000
      && NativeHost.inFlightTimeoutMs < UnixSocketClient.defaultTimeoutSec * 1000
      && UnixSocketClient.defaultTimeoutSec == 25,
    "Expected strict timeout gradient: 15s/17s < 22s < 25s")

  // 180s TTL boundary check: 179s alive vs 181s expired
  let rec179 = HostRecord(
    connected: true, pid: myPid, profileDir: "Default",
    socketPath: mockStateDir.appendingPathComponent("ttl.sock").path,
    updatedAtMs: now - 179_000, extVersion: "5.1.0")
  let rec181 = HostRecord(
    connected: true, pid: myPid, profileDir: "Default",
    socketPath: mockStateDir.appendingPathComponent("ttl.sock").path,
    updatedAtMs: now - 181_000, extVersion: "5.1.0")
  precondition(
    BridgePaths.isHostRecordAlive(rec179, nowMs: now),
    "Host record at 179s must still be alive under 180s TTL")
  precondition(
    !BridgePaths.isHostRecordAlive(rec181, nowMs: now),
    "Host record at 181s must be expired under 180s TTL")

  // 2. v4 -> v5 SharedConfig migration & customProfiles omission when empty
  let fresh = SharedConfig.default
  precondition(
    fresh.schemaVersion == 5 && fresh.activeProfileDir == "Default"
      && fresh.autoRefreshMinutes == 10 && fresh.cooldownSec == 60)
  let legacyV4 =
    #"{"schemaVersion":4,"targetURL":"https://gemini.google.com/u/2/usage","metricMode":"used","menuBarStyle":"sparkle_percent","cooldownSec":90,"autoRefreshMinutes":15}"#
    .data(using: .utf8)!
  guard let migrated = SharedConfigStore.decodeAndValidate(from: legacyV4) else {
    preconditionFailure("v4 migration failed")
  }
  precondition(
    migrated.schemaVersion == 5 && migrated.autoRefreshMinutes == 15 && migrated.cooldownSec == 90
      && migrated.metricMode == "used" && migrated.menuBarStyle == "sparkle_percent")
  let encodedV5 = String(data: try! JSONEncoder().encode(migrated), encoding: .utf8) ?? ""
  precondition(
    !encodedV5.contains("targetURL") && !encodedV5.contains("customProfiles"),
    "Must drop targetURL and omit empty customProfiles")

  // 3. safeProfileKey traversal & invalid character rejection
  precondition(
    BridgePaths.safeProfileKey("Default") == "Default"
      && BridgePaths.safeProfileKey("Profile 12") == "Profile_12")
  for bad in [
    "", ".", "..", "../Default", "Default/../Evil", "a..b", "Profile/1", "Profile\\1", "Profile$1",
    "配置1",
  ] {
    precondition(BridgePaths.safeProfileKey(bad) == nil, "Expected safeProfileKey to reject \(bad)")
  }

  // 4. ChromeProfileScanner: zero PII, is_using_default_name, array & numeric bitmask disable_reasons, cache fallback
  let localStateJSON = """
    {"profile":{"info_cache":{
      "Default":{"is_ephemeral":false,"is_using_default_name":true,"name":"用户1","gaia_name":"工作主号","user_name":"p1@example.com","gaia_id":"10001"},
      "Profile 1":{"is_ephemeral":false,"is_using_default_name":false,"name":"个人备用","gaia_name":"Ignored","user_name":"p2@example.com","gaia_id":"10002"},
      "Profile 2":{"is_ephemeral":false,"is_using_default_name":false,"name":"user@example.com","gaia_name":"个人备用"},
      "Profile 3":{"is_ephemeral":false,"name":"位掩码禁用"},
      "Profile 4":{"is_ephemeral":false,"name":"数组禁用"},
      "Guest Profile":{"is_ephemeral":true,"name":"访客"}
    }}}
    """
  try! localStateJSON.data(using: .utf8)!.write(
    to: mockChromeDir.appendingPathComponent("Local State"))
  func writePrefs(_ dir: String, _ file: String, _ json: String) {
    let p = mockChromeDir.appendingPathComponent(dir, isDirectory: true)
    try! fm.createDirectory(at: p, withIntermediateDirectories: true)
    try! json.data(using: .utf8)!.write(to: p.appendingPathComponent(file))
  }
  writePrefs(
    "Default", "Secure Preferences",
    #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":0}}}}"#
  )
  writePrefs(
    "Profile 1", "Preferences",
    #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":[]}}}}"#
  )
  writePrefs("Profile 2", "Preferences", #"{"extensions":{"settings":{"other_id":{"state":1}}}}"#)
  writePrefs(
    "Profile 3", "Secure Preferences",
    #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":4}}}}"#
  )
  writePrefs(
    "Profile 4", "Preferences",
    #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":[1]}}}}"#
  )

  let scanned = ChromeProfileScanner.scanProfiles(
    chromeBaseDir: mockChromeDir, connectedProfileDirs: ["Default"])
  precondition(
    scanned.count == 5 && !String(describing: scanned).contains("@example.com")
      && !String(describing: scanned).contains("10001"))
  let byDir = Dictionary(uniqueKeysWithValues: scanned.map { ($0.dir, $0) })
  precondition(byDir["Default"]?.displayName == "工作主号" && byDir["Default"]?.status == .connected)
  precondition(
    byDir["Profile 1"]?.displayName == "个人备用" && byDir["Profile 1"]?.status == .chromeClosed)
  precondition(
    byDir["Profile 2"]?.displayName == "个人备用" && byDir["Profile 2"]?.status == .extensionMissing)
  precondition(
    byDir["Profile 3"]?.extensionInstalled == false
      && byDir["Profile 4"]?.extensionInstalled == false)

  // Duplicate-name disambiguation & concise menu titles
  let dupEntries = MenuTitleFormatter.buildProfileMenuEntries(
    profiles: scanned, activeProfileDir: "Default")
  let dupTitles = dupEntries.compactMap {
    if case .item(_, let t, _) = $0 { return t } else { return nil }
  }
  precondition(
    dupTitles.contains("个人备用 (Profile 1)（未打开）") && dupTitles.contains("个人备用 (Profile 2)（未安装扩展）"))
  precondition(dupTitles.contains("工作主号（已连接）"))
  precondition(
    MenuTitleFormatter.autoRefreshPresets.map(\.title) == [
      "5 分钟", "10 分钟（默认）", "15 分钟", "30 分钟", "仅手动",
    ])

  // writeProfilesCache (0600) + App Data Protection fallback + customProfiles merge
  let cacheFile = tempRoot.appendingPathComponent("profiles-cache.json")
  precondition(
    ChromeProfileScanner.writeProfilesCache(
      [
        CachedChromeProfile(dir: "Default", displayName: "工作主号 a@b.com", extensionInstalled: true),
        CachedChromeProfile(dir: "Profile 2", displayName: "测试号", extensionInstalled: false),
      ], to: cacheFile))
  let cachePerms =
    (try? fm.attributesOfItem(atPath: cacheFile.path)[.posixPermissions] as? Int) ?? 0
  precondition((cachePerms & 0o777) == 0o600, "chrome-profiles-cache.json must be 0600")
  let fallbackProfiles = ChromeProfileScanner.scanProfiles(
    chromeBaseDir: tempRoot.appendingPathComponent("Unreadable", isDirectory: true),
    connectedProfileDirs: ["Default"],
    customProfiles: [CustomChromeProfile(dir: "Profile 9", displayName: "自定义号")],
    cacheURL: cacheFile
  )
  precondition(
    fallbackProfiles.count == 3
      && fallbackProfiles.first(where: { $0.dir == "Default" })?.displayName == "工作主号")

  // 5. ChromeLauncher arguments, lazy legacy snapshot migration, socket strict matching, ViewModel drift & spa_loading_timeout
  precondition(
    ChromeLauncher.launchArguments(
      profileDir: "Profile 1", urlString: "https://gemini.google.com/usage") == [
        "--profile-directory=Profile 1", "https://gemini.google.com/usage",
      ])

  let encoder = JSONEncoder()
  let legacySnap = UsageSnapshot(
    schemaVersion: 4, status: "ok", updatedAtMs: now - 30_000, lastAttemptAtMs: now - 30_000,
    cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
    items: [
      QuotaItem(
        windowKind: "current", label: "当前用量", percent: 12, valueKind: "used", resetText: "",
        resetAtMs: now + 3600_000)
    ],
    summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
  )
  BridgePaths.ensureSecureStateDirs()
  try! encoder.encode(legacySnap).write(to: BridgePaths.legacySnapshotURL)
  let p1URL = BridgePaths.snapshotURL(
    for: "Profile 1", installedProfileDirs: ["Default", "Profile 1"])
  precondition(
    !fm.fileExists(atPath: p1URL.path) && fm.fileExists(atPath: BridgePaths.legacySnapshotURL.path))
  let defURL = BridgePaths.snapshotURL(
    for: "Default", installedProfileDirs: ["Default", "Profile 1"])
  precondition(
    fm.fileExists(atPath: defURL.path) && !fm.fileExists(atPath: BridgePaths.legacySnapshotURL.path)
  )

  let recDef = HostRecord(
    connected: true, pid: myPid, profileDir: "Default",
    socketPath: mockStateDir.appendingPathComponent("b.sock").path, updatedAtMs: now)
  let recUnbound = HostRecord(
    connected: true, pid: myPid, profileDir: nil,
    socketPath: mockStateDir.appendingPathComponent("u.sock").path, updatedAtMs: now + 10)
  precondition(
    BridgePaths.selectSocketForProfile("Default", from: [recUnbound, recDef]) == recDef.socketPath)
  precondition(BridgePaths.selectSocketForProfile("Profile 1", from: [recUnbound, recDef]) == nil)
  precondition(
    UnixSocketClient.sendLine("{}", socketPath: "/tmp/evil.sock") == .failure(.invalidPath))

  let activeItems = [
    QuotaItem(
      windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "",
      resetAtMs: now + 3600_000),
    QuotaItem(
      windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "",
      resetAtMs: now + 3 * 86400_000),
  ]
  let vm5 = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "ok", updatedAtMs: now - 5 * 60_000, lastAttemptAtMs: now - 5 * 60_000,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: activeItems,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"),
    previewConfig: SharedConfig(autoRefreshMinutes: 10), previewConnected: true, previewNowMs: now,
    previewExtVersion: "5.1.0", previewAppVersion: "5.1.0"
  )
  precondition(
    !vm5.shouldTriggerRefresh(manual: false) && vm5.shouldTriggerRefresh(manual: true)
      && vm5.footerStatusText == "5 分钟前同步" && !vm5.hasExtensionVersionDrift
      && vm5.extensionDriftNoticeText == nil)

  // Extension version drift gentle inline reminder (non-blocking)
  let vmDrift = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "ok", updatedAtMs: now - 30_000, lastAttemptAtMs: now - 30_000,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: activeItems,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"),
    previewConnected: true, previewNowMs: now, previewExtVersion: "5.0.0",
    previewAppVersion: "5.1.0"
  )
  precondition(
    vmDrift.hasExtensionVersionDrift
      && vmDrift.extensionDriftNoticeText == "扩展仍为旧版，请在 Chrome 扩展页点 ↻ 刷新"
      && vmDrift.snapshot.items.count == 2 && vmDrift.inlineNoticeText == nil,
    "Extension version drift must surface gentle inline reminder without blocking quota display")

  let vmNewerExt = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "ok", updatedAtMs: now - 30_000, lastAttemptAtMs: now - 30_000,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: activeItems,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"),
    previewConnected: true, previewNowMs: now, previewExtVersion: "5.10.0",
    previewAppVersion: "5.2.0"
  )
  precondition(!vmNewerExt.hasExtensionVersionDrift && vmNewerExt.extensionDriftNoticeText == nil)

  // Cold-start spa_loading_timeout clear Chinese status & tooltip
  let vmColdSlowEmpty = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "error", updatedAtMs: 0, lastAttemptAtMs: now - 5_000,
      cooldownUntilMs: now + 55_000, backoffUntilMs: 0, planTier: nil, items: [],
      summaryLines: [], errorCode: "spa_loading_timeout", errorText: "用量页加载超时",
      source: "silent_tab"),
    previewConnected: true, previewNowMs: now
  )
  precondition(
    vmColdSlowEmpty.emptyTransientHintText == "后台页面加载较慢，稍后重试或点原页查看"
      && vmColdSlowEmpty.footerTooltipText.contains("后台页面加载较慢，稍后重试或点原页查看"),
    "Expected clear Chinese spa_loading_timeout guidance")

  let vmManual = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "ok", updatedAtMs: now - 60 * 60_000, lastAttemptAtMs: now - 60 * 60_000,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: activeItems,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"),
    previewConfig: SharedConfig(autoRefreshMinutes: 0), previewConnected: true, previewNowMs: now
  )
  precondition(
    !vmManual.shouldTriggerRefresh(manual: false) && vmManual.shouldTriggerRefresh(manual: true))

  // 6. AppUpdateChecker dual-channel ETag/404-tags/URL-whitelist/cooldown/backoff/ViewModel tests
  runAppUpdateCheckerSelfTests(
    tempRoot: tempRoot, mockChromeDir: mockChromeDir, activeItems: activeItems, now: now)

  // 7. Live Subprocess E2E Test of Pure-Swift NativeHost (--native-host & chrome-extension://)
  runNativeHostSubprocessE2ETests(tempRoot: tempRoot, now: now)

  print(
    "SWIFT_SELF_TEST: ALL_PASSED (v5.2.0 pure-Swift hardened suite: dual-channel GitHub update checker + ETag/24h-cooldown/1h-backoff + URL whitelist + dismissedVersion + slim StateEnvelope + NativeHost live E2E)"
  )
}

@MainActor
private func runNativeHostSubprocessE2ETests(tempRoot: URL, now: Double) {
  let fm = FileManager.default
  let execPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
  let e2eHome = tempRoot.appendingPathComponent("h", isDirectory: true)
  let e2eState = e2eHome.appendingPathComponent(".gemini-usage", isDirectory: true)
  let e2eChrome = tempRoot.appendingPathComponent("ec", isDirectory: true)
  try! fm.createDirectory(at: e2eHome, withIntermediateDirectories: true)
  try! fm.createDirectory(
    at: e2eChrome.appendingPathComponent("Default", isDirectory: true),
    withIntermediateDirectories: true)

  try! #"{"profile":{"info_cache":{"Default":{"is_ephemeral":false,"name":"工作主号"}}}}"#.data(
    using: .utf8)!.write(to: e2eChrome.appendingPathComponent("Local State"))
  try!
    #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":0}}}}"#
    .data(using: .utf8)!.write(to: e2eChrome.appendingPathComponent("Default/Secure Preferences"))

  // Detect if current environment allows AF_UNIX bind (true on real macOS; Seatbelt sandbox may return EPERM)
  var afUnixBindAllowed = false
  let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
  if probeFD >= 0 {
    let probeSock = tempRoot.appendingPathComponent("p.sock").path
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = probeSock.utf8CString
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    withUnsafeMutablePointer(to: &addr.sun_path) {
      $0.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
        for i in 0..<bytes.count { dst[i] = bytes[i] }
      }
    }
    if withUnsafePointer(
      to: &addr,
      {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(probeFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }) == 0
    {
      afUnixBindAllowed = true
    } else {
      precondition(errno == EPERM, "Unexpected AF_UNIX bind error: \(errno)")
    }
    Darwin.close(probeFD)
    _ = Darwin.unlink(probeSock)
  }

  final class LiveHostSession: @unchecked Sendable {
    let proc = Process(), inPipe = Pipe(), outPipe = Pipe()
    private let lock = NSLock()
    private var buffer = Data()

    init(execPath: String, home: String, chromeDir: String, arg: String = "--native-host") {
      proc.executableURL = URL(fileURLWithPath: execPath)
      proc.arguments = [arg]
      proc.environment = ["HOME": home, "GEMINI_USAGE_CHROME_DIR": chromeDir]
      proc.standardInput = inPipe
      proc.standardOutput = outPipe
      proc.standardError = Pipe()
      outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
        let chunk = fh.availableData
        guard !chunk.isEmpty, let self else { return }
        self.lock.lock()
        self.buffer.append(chunk)
        self.lock.unlock()
      }
      try! proc.run()
    }

    func send(_ obj: [String: Any]) {
      let body = try! JSONSerialization.data(withJSONObject: obj)
      var lenLE = UInt32(body.count).littleEndian
      var frame = Data()
      withUnsafeBytes(of: &lenLE) { frame.append(contentsOf: $0) }
      frame.append(body)
      try! inPipe.fileHandleForWriting.write(contentsOf: frame)
    }

    func waitForFrame(timeout: TimeInterval = 3.0, matching predicate: ([String: Any]) -> Bool)
      -> [String: Any]?
    {
      let deadline = Date().addingTimeInterval(timeout)
      var cursor = 0
      while Date() < deadline {
        lock.lock()
        while cursor + 4 <= buffer.count {
          let len = Int(
            buffer.subdata(in: cursor..<(cursor + 4)).withUnsafeBytes {
              $0.loadUnaligned(as: UInt32.self).littleEndian
            })
          guard cursor + 4 + len <= buffer.count else { break }
          let slice = buffer.subdata(in: (cursor + 4)..<(cursor + 4 + len))
          cursor += 4 + len
          if let obj = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any],
            predicate(obj)
          {
            buffer.removeSubrange(0..<cursor)
            lock.unlock()
            return obj
          }
        }
        lock.unlock()
        Thread.sleep(forTimeInterval: 0.015)
      }
      return nil
    }

    func closeAndWait() {
      outPipe.fileHandleForReading.readabilityHandler = nil
      try? inPipe.fileHandleForWriting.close()
      let deadline = Date().addingTimeInterval(3.0)
      while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.015) }
      if proc.isRunning { proc.terminate() }
    }
  }

  let prevStateDir = BridgePaths.customStateDir
  BridgePaths.customStateDir = e2eState
  defer { BridgePaths.customStateDir = prevStateDir }

  // A) probeHost clean `env -i HOME=...` handshake test
  let probeEnv = afUnixBindAllowed ? [:] : ["GEMINI_USAGE_CHROME_DIR": e2eChrome.path]
  let savedHome = getenv("HOME").map { String(cString: $0) }
  setenv("HOME", e2eHome.path, 1)
  let probeOK = NativeHost.probeHost(executablePath: execPath, extraEnv: probeEnv)
  if let savedHome { setenv("HOME", savedHome, 1) } else { unsetenv("HOME") }
  precondition(probeOK, "Expected NativeHost.probeHost env -i handshake to succeed")

  // B) Single-profile auto-bind + ping/pong with extVersion + slim StateEnvelope verification
  let host1 = LiveHostSession(
    execPath: execPath, home: e2eHome.path, chromeDir: e2eChrome.path,
    arg: "chrome-extension://nnicicidikekpkldgibphoolhpaaegjg/")
  defer { host1.closeAndWait() }

  host1.send(["type": "ping", "reqId": 42, "extVersion": "5.0.0"])
  guard let pong1 = host1.waitForFrame(matching: { ($0["type"] as? String) == "pong" }) else {
    preconditionFailure("Expected pong frame from live --native-host")
  }
  let allowedEnvelopeKeys: Set<String> = [
    "type", "pid", "boundProfileDir", "boundDisplayName", "inFlight", "reqId", "schemaVersion",
  ]
  precondition(
    Set(pong1.keys) == allowedEnvelopeKeys,
    "StateEnvelope must contain exact 7 minimal extension fields, got keys: \(pong1.keys)")
  precondition((pong1["reqId"] as? Int) == 42 && (pong1["schemaVersion"] as? Int) == 5)
  precondition(
    (pong1["boundProfileDir"] as? String) == "Default",
    "Expected single-profile auto-bind to Default")
  precondition(
    (pong1["boundDisplayName"] as? String) == "工作主号",
    "Expected boundDisplayName to match Default profile")
  _ = host1.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })

  guard let host1Pid = pong1["pid"] as? Int else { preconditionFailure("Missing host1 pid") }
  let host1FileURL = BridgePaths.hostsDir.appendingPathComponent("host-\(host1Pid).json")
  guard let host1RecOld = BridgePaths.readJSON(HostRecord.self, from: host1FileURL) else {
    preconditionFailure("Expected host-\(host1Pid).json on disk")
  }
  precondition(
    host1RecOld.extVersion == "5.0.0",
    "Expected HostRecord.extVersion to persist 5.0.0 from ping")

  host1.send(["type": "hello", "profileDir": "Default", "extVersion": "5.1.0", "reqId": 43])
  _ = host1.waitForFrame(matching: {
    ($0["type"] as? String) == "state_sync" && ($0["reqId"] as? Int) == 43
  })
  guard let host1RecUpdated = BridgePaths.readJSON(HostRecord.self, from: host1FileURL) else {
    preconditionFailure("Expected updated host-\(host1Pid).json")
  }
  precondition(
    host1RecUpdated.extVersion == "5.1.0",
    "Expected HostRecord.extVersion to update to 5.1.0 on hello")

  // If AF_UNIX bind is allowed, verify liveHosts 179s/181s TTL on disk AND verify removed socket `status` cmd returns unknown_cmd
  if afUnixBindAllowed {
    let allowedPrefix = e2eState.standardizedFileURL.path + "/"
    let liveNow = Date().timeIntervalSince1970 * 1000
    let live179 = BridgePaths.liveHosts(nowMs: liveNow + 179_000)
    precondition(
      live179.contains(where: { $0.pid == Int32(host1Pid) && $0.extVersion == "5.1.0" }),
      "liveHosts must retain host at +179s and preserve extVersion")
    let live181 = BridgePaths.liveHosts(nowMs: liveNow + 181_000)
    precondition(
      !live181.contains(where: { $0.pid == Int32(host1Pid) }),
      "liveHosts must expire host at +181s")

    if let host1Sock = BridgePaths.socketForProfile("Default"),
      case .success(let unknownReply) = UnixSocketClient.sendLine(
        #"{"cmd":"status"}"#, socketPath: host1Sock, allowedPrefix: allowedPrefix, timeoutSec: 5)
    {
      precondition(
        unknownReply.contains(#""status":"unknown_cmd""#),
        "Removed v4 socket status branch must return unknown_cmd, got \(unknownReply)")
    } else {
      preconditionFailure("Expected socket reply for removed status command")
    }
  }

  // C) Anti-hijack: 2nd host attempting hello with already-claimed "Default" clears binding & emits profile_resolved: null
  let host2 = LiveHostSession(
    execPath: execPath, home: e2eHome.path, chromeDir: e2eChrome.path, arg: "--native-host")
  defer { host2.closeAndWait() }

  host2.send(["type": "hello", "profileDir": "Default", "extVersion": "5.1.0", "reqId": 7])
  guard
    let resolvedConflict = host2.waitForFrame(matching: {
      ($0["type"] as? String) == "profile_resolved"
    })
  else {
    preconditionFailure("Expected profile_resolved conflict frame from host2")
  }
  precondition(resolvedConflict["profileDir"] is NSNull, "Conflict must emit profileDir: null")
  guard let syncConflict = host2.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else {
    preconditionFailure("Expected state_sync after conflict")
  }
  precondition(
    syncConflict["boundProfileDir"] is NSNull && syncConflict["boundDisplayName"] is NSNull
      && Set(syncConflict.keys) == allowedEnvelopeKeys)

  // D) Expired pending-bind rejected + valid customProfiles claim_bind single-use consumption
  SharedConfigStore.shared.save(
    SharedConfig(
      activeProfileDir: "Profile 9",
      customProfiles: [CustomChromeProfile(dir: "Profile 9", displayName: "自定义测试号")]
    ))
  let expiredPayload = PendingBindPayload(
    schemaVersion: 5, nonce: "00112233445566778899aabbccddeeff", profileDir: "Profile 9",
    createdAtMs: Int64(now - 90_000), expiresAtMs: Int64(now - 1_000))
  BridgePaths.writeJSON(expiredPayload, to: BridgePaths.pendingBindURL)
  host2.send(["type": "claim_bind", "nonce": "00112233445566778899aabbccddeeff"])
  guard let syncExpired = host2.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else { preconditionFailure("Expected state_sync") }
  precondition(
    syncExpired["boundProfileDir"] is NSNull
      && !fm.fileExists(atPath: BridgePaths.pendingBindURL.path))

  guard let validNonce = BridgePaths.writePendingBind(profileDir: "Profile 9", ttlSec: 60) else {
    preconditionFailure("writePendingBind failed")
  }
  // Anti-hijack guard: host1 (already bound to Default) must ignore claim_bind for Profile 9 and leave nonce intact
  host1.send(["type": "claim_bind", "nonce": validNonce])
  guard let host1Sync = host1.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else { preconditionFailure("Expected state_sync on host1") }
  precondition(
    (host1Sync["boundProfileDir"] as? String) == "Default"
      && fm.fileExists(atPath: BridgePaths.pendingBindURL.path),
    "Already-bound host must NOT hijack or consume another profile's pending bind")

  host2.send(["type": "claim_bind", "nonce": validNonce])
  guard
    let resolvedBind = host2.waitForFrame(matching: {
      ($0["type"] as? String) == "profile_resolved"
    })
  else { preconditionFailure("Expected profile_resolved") }
  precondition(
    (resolvedBind["profileDir"] as? String) == "Profile 9"
      && !fm.fileExists(atPath: BridgePaths.pendingBindURL.path))
  guard let syncBind = host2.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else { preconditionFailure("Expected state_sync after claim_bind") }
  precondition(
    (syncBind["boundDisplayName"] as? String) == "自定义测试号",
    "Expected boundDisplayName after claim_bind")

  let cachedAfterClaim = ChromeProfileScanner.readProfilesCache(from: BridgePaths.profilesCacheURL)
  precondition(
    cachedAfterClaim.first(where: { $0.dir == "Profile 9" })?.extensionInstalled == true,
    "claim_bind must mark extensionInstalled: true in chrome-profiles-cache.json")

  // Replaying same consumed nonce AND attempting to claim Default (already owned by host1) on a 3rd host must fail
  let host3 = LiveHostSession(
    execPath: execPath, home: e2eHome.path, chromeDir: e2eChrome.path, arg: "--native-host")
  host3.send(["type": "claim_bind", "nonce": validNonce])
  guard let syncReplay = host3.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else { preconditionFailure("Expected state_sync") }
  precondition(syncReplay["boundProfileDir"] is NSNull, "Replayed nonce must NOT bind host3")
  guard let defaultNonce = BridgePaths.writePendingBind(profileDir: "Default", ttlSec: 60) else {
    preconditionFailure("writePendingBind for Default failed")
  }
  host3.send(["type": "claim_bind", "nonce": defaultNonce])
  guard let syncSteal = host3.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  else { preconditionFailure("Expected state_sync") }
  precondition(
    syncSteal["boundProfileDir"] is NSNull, "host3 must NOT steal Default already claimed by host1")
  try? fm.removeItem(at: BridgePaths.pendingBindURL)
  host3.closeAndWait()

  // E) Per-profile refresh-<key>.lock contention + refresh dispatch + raw usage_result normalization & persistence
  let lockURL = e2eState.appendingPathComponent("refresh-Profile_9.lock")
  let foreignLock =
    #"{"pid":\#(ProcessInfo.processInfo.processIdentifier),"profileDir":"Profile 9","startedAtMs":\#(now),"expiresAtMs":\#(now + 15_000)}"#
  BridgePaths.writeSecureFileAtomic(data: foreignLock.data(using: .utf8)!, to: lockURL)

  let rawBrowserItems: [[String: Any]] = [
    [
      "windowKind": "weekly", "headingExplicit": true, "percent": 65, "valueKind": "used",
      "resetText": "周一 06:00", "resetAtMs": now + 3 * 86400_000,
    ],
    [
      "windowKind": "current", "headingExplicit": true, "percent": 22, "valueKind": "used",
      "resetText": "重置时间：18:00", "resetAtMs": now + 3600_000,
    ],
  ]

  if afUnixBindAllowed {
    guard let host2Sock = BridgePaths.socketForProfile("Profile 9") else {
      preconditionFailure("Expected live Unix socket for Profile 9")
    }
    let allowedPrefix = e2eState.standardizedFileURL.path + "/"
    if case .success(let lockedReply) = UnixSocketClient.sendLine(
      #"{"cmd":"refresh"}"#, socketPath: host2Sock, allowedPrefix: allowedPrefix, timeoutSec: 5)
    {
      precondition(
        lockedReply.contains(#""status":"cooldown""#),
        "Expected cooldown while locked, got \(lockedReply)")
    } else {
      preconditionFailure("Socket refresh while locked failed")
    }
    try? fm.removeItem(at: lockURL)

    final class ResultBox: @unchecked Sendable {
      var value: Result<String, UnixSocketClient.SocketError>?
    }
    let box = ResultBox()
    let sockDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      box.value = UnixSocketClient.sendLine(
        #"{"cmd":"refresh"}"#, socketPath: host2Sock, allowedPrefix: allowedPrefix, timeoutSec: 8)
      sockDone.signal()
    }
    guard let fetchCmd = host2.waitForFrame(matching: { ($0["type"] as? String) == "fetch_usage" })
    else { preconditionFailure("Expected fetch_usage") }
    precondition(
      (fetchCmd["url"] as? String) == "https://gemini.google.com/usage"
        && fm.fileExists(atPath: lockURL.path))

    host2.send([
      "type": "usage_result", "ok": true, "source": "silent_tab", "accountPath": "/u/0/usage",
      "planTier": "ultra", "items": rawBrowserItems,
    ])
    precondition(sockDone.wait(timeout: .now() + 5.0) == .success)
    guard case .success(let okLine) = box.value, okLine.contains(#""status":"ok""#) else {
      preconditionFailure("Expected status:ok socket reply, got \(String(describing: box.value))")
    }
  } else {
    // Under Seatbelt sandbox (AF_UNIX bind EPERM): verify lock contention & full request_refresh -> fetch_usage -> usage_result over Native Messaging stdio
    host2.send(["type": "request_refresh", "url": "https://gemini.google.com/usage"])
    guard
      let blockedSync = host2.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
    else { preconditionFailure("Expected state_sync when locked") }
    precondition(
      (blockedSync["inFlight"] as? Bool) == false,
      "Foreign per-profile refresh lock must block inFlight")
    try? fm.removeItem(at: lockURL)

    host2.send(["type": "request_refresh", "url": "https://gemini.google.com/usage"])
    guard let fetchCmd = host2.waitForFrame(matching: { ($0["type"] as? String) == "fetch_usage" })
    else { preconditionFailure("Expected fetch_usage") }
    precondition(
      (fetchCmd["url"] as? String) == "https://gemini.google.com/usage"
        && fm.fileExists(atPath: lockURL.path))

    host2.send([
      "type": "usage_result", "ok": true, "source": "silent_tab", "accountPath": "/u/0/usage",
      "planTier": "ultra", "items": rawBrowserItems,
    ])
    _ = host2.waitForFrame(matching: { ($0["type"] as? String) == "state_sync" })
  }

  precondition(
    !fm.fileExists(atPath: lockURL.path),
    "refresh-Profile_9.lock must be released after usage_result")
  let snapURL = e2eState.appendingPathComponent("snapshots/Profile_9.json")
  guard let savedSnap = BridgePaths.readJSON(UsageSnapshot.self, from: snapURL) else {
    preconditionFailure("Expected snapshots/Profile_9.json")
  }
  let snapPerms = (try? fm.attributesOfItem(atPath: snapURL.path)[.posixPermissions] as? Int) ?? 0
  precondition(
    (snapPerms & 0o777) == 0o600 && savedSnap.profileDir == "Profile 9"
      && savedSnap.planTier == "ULTRA" && savedSnap.items.count == 2
      && savedSnap.items[0].canonicalKind == "current" && savedSnap.items[0].label == "当前用量"
      && savedSnap.items[0].percent == 22 && savedSnap.items[1].canonicalKind == "weekly"
      && savedSnap.items[1].label == "每周用量" && savedSnap.items[1].percent == 65)

  host1.closeAndWait()
  host2.closeAndWait()
  let leftoverHosts =
    (try? fm.contentsOfDirectory(atPath: e2eState.appendingPathComponent("hosts").path)) ?? []
  precondition(leftoverHosts.isEmpty, "Clean EOF shutdown must unlink all host-<pid>.json files")
}

@MainActor
private func awaitOnMainRunLoop<T>(_ operation: @escaping @MainActor () async -> T) -> T {
  var result: T? = nil
  var finished = false
  Task { @MainActor in
    result = await operation()
    finished = true
  }
  let deadline = Date().addingTimeInterval(10.0)
  while !finished && Date() < deadline {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
  }
  precondition(finished, "Async self-test timed out on MainActor RunLoop")
  return result!
}

private final class MockUpdateTransport: UpdateHTTPTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
  private let lock = NSLock()
  private var requests: [URLRequest] = []
  private var handler: Handler?

  func reset(_ nextHandler: @escaping Handler) {
    lock.lock()
    requests.removeAll()
    handler = nextHandler
    lock.unlock()
  }

  var recordedRequests: [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }

  private func recordAndFetchHandler(_ request: URLRequest) -> Handler? {
    lock.lock()
    defer { lock.unlock() }
    requests.append(request)
    return handler
  }

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    guard let h = recordAndFetchHandler(request) else { throw URLError(.badServerResponse) }
    let (status, headers, body) = try h(request)
    let resp = HTTPURLResponse(
      url: request.url ?? AppUpdateChecker.latestReleaseAPIURL,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
    return (body, resp)
  }
}

private func makeTestAtomFeed(
  entries: [(tag: String, title: String, href: String, contentHTML: String)]
) -> Data {
  let ghHost = AppUpdateChecker.githubWebHost
  let items = entries.map { e in
    """
      <entry>
        <id>tag:\(ghHost),2008:Repository/1487175092/\(e.tag)</id>
        <link rel="alternate" type="text/html" href="\(e.href)"/>
        <title>\(e.title)</title>
        <content type="html">\(e.contentHTML)</content>
      </entry>
    """
  }.joined(separator: "\n")
  let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Release notes</title>
    \(items)
    </feed>
    """
  return Data(xml.utf8)
}

@MainActor
private func runAppUpdateCheckerSelfTests(
  tempRoot: URL, mockChromeDir: URL, activeItems: [QuotaItem], now: Double
) {
  let fm = FileManager.default
  let httpsPrefix = ["https:", ""].joined(separator: "/")
  let httpPrefix = ["http:", ""].joined(separator: "/")
  let ghHost = AppUpdateChecker.githubWebHost
  let slug = AppUpdateChecker.repositorySlug
  let upSeg = String(repeating: ".", count: 2)

  // A) SemanticVersion strict formal release & prerelease filtering
  precondition(UsageViewModel.fallbackAppVersion == "5.2.0")
  precondition(SemanticVersion.isStableRelease("v5.2.0"))
  precondition(SemanticVersion.isStableRelease("V5.10.1+build.9"))
  precondition(!SemanticVersion.isStableRelease("v5.3.0-alpha.1"))
  precondition(!SemanticVersion.isStableRelease("v5.3.0-beta"))
  precondition(!SemanticVersion.isStableRelease("5.3.0-rc.1"))
  precondition(SemanticVersion.parse("5.2.0-") == nil, "Trailing empty prerelease dash must fail")
  precondition(SemanticVersion.isNewerStableRelease("v5.3.0", than: "5.2.0"))
  precondition(SemanticVersion.isNewerStableRelease("V5.10.0", than: "5.2.0"))
  precondition(SemanticVersion.isNewerStableRelease("5.2.1", than: "5.2"))
  precondition(!SemanticVersion.isNewerStableRelease("5.2", than: "5.2.0"))
  precondition(!SemanticVersion.isNewerStableRelease("5.2.0", than: "5.2.0"))
  precondition(!SemanticVersion.isNewerStableRelease("5.1.9", than: "5.2.0"))
  precondition(
    !SemanticVersion.isNewerStableRelease("v5.3.0-alpha.1", than: "5.2.0")
      && !SemanticVersion.isNewerStableRelease("v5.3.0-beta.2", than: "5.2.0")
      && !SemanticVersion.isNewerStableRelease("v5.3.0-rc.1", than: "5.2.0"),
    "Prerelease versions must never be recommended as formal updates")

  // B) URL security whitelist validation & fallback (only /releases, /releases/latest, /releases/tag/<tag>)
  let canonicalReleases = "\(httpsPrefix)/\(ghHost)/\(slug)/releases"
  precondition(AppUpdateChecker.releasesPageURLString == canonicalReleases)
  let validTagURL = "\(canonicalReleases)/tag/v5.3.0"
  let validLatestURL = "\(canonicalReleases)/latest"
  precondition(AppUpdateChecker.isValidWhitelistedReleaseURL(canonicalReleases))
  precondition(AppUpdateChecker.isValidWhitelistedReleaseURL(validLatestURL))
  precondition(AppUpdateChecker.isValidWhitelistedReleaseURL(validTagURL))
  precondition(
    AppUpdateChecker.validatedReleaseURLString(
      "\(httpsPrefix)/\(ghHost)/esmeralda-11/gemini-usage-menubar/RELEASES/TAG/v5.3.0/"
    ) == validTagURL)
  precondition(
    AppUpdateChecker.validatedReleaseURLString(
      "\(httpsPrefix)/\(ghHost)/esmeralda-11/gemini-usage-menubar/RELEASES/LATEST/"
    ) == validLatestURL)
  precondition(AppUpdateChecker.sanitizeReleaseTag(".") == nil)

  let badURLs = [
    "",
    "javascript:alert(1)",
    "\(httpPrefix)/\(ghHost)/\(slug)/releases/tag/v5.3.0",
    "\(httpsPrefix)/evil.example.org/\(slug)/releases",
    "\(httpsPrefix)/acct@\(ghHost)/\(slug)/releases",
    "\(httpsPrefix)/\(ghHost):8443/\(slug)/releases",
    "\(httpsPrefix)/\(ghHost)/\(slug)-evil/releases",
    "\(httpsPrefix)/\(ghHost)/\(slug)",
    "\(httpsPrefix)/\(ghHost)/\(slug)/issues/1",
    "\(canonicalReleases)/download/v5.3.0/GeminiUsage.dmg",
    "\(canonicalReleases)/new",
    "\(canonicalReleases)/tag/v5.3.0/extra",
    "\(canonicalReleases)/tag/\(upSeg)/\(upSeg)/other/repo",
    "\(canonicalReleases)/tag/%2e%2e/evil",
    "\(canonicalReleases)/tag/v5%2f..%2fevil",
    "\(canonicalReleases)/tag/v5%5cevil",
    "\(validTagURL)?redirect=evil",
    "\(validTagURL)#frag",
  ]
  for bad in badURLs {
    precondition(
      !AppUpdateChecker.isValidWhitelistedReleaseURL(bad)
        && AppUpdateChecker.validatedReleaseURLString(bad) == canonicalReleases,
      "Expected URL whitelist to reject and fallback to canonical releases page for: \(bad)")
  }

  // C) Primary channel: rate-limit-free releases.atom 200 (multi-entry highest stable, prerelease skip, HTML summary + PII redaction), ETag 304 & 24h cooldown
  let stateFile = tempRoot.appendingPathComponent("update-state-test.json")
  let mock = MockUpdateTransport()
  let fakeEmail = ["maintainer", "example.org"].joined(separator: "@")

  mock.reset { req in
    precondition(req.url == AppUpdateChecker.releasesFeedURL)
    precondition(req.timeoutInterval == 8.0, "Expected 8s URLRequest timeout")
    precondition(
      req.value(forHTTPHeaderField: "Accept") == "application/atom+xml, application/xml;q=0.9")
    precondition(req.value(forHTTPHeaderField: "User-Agent") == "GeminiUsageMenuBar/5.2.0")
    precondition(req.value(forHTTPHeaderField: "If-None-Match") == nil)
    let feed = makeTestAtomFeed(entries: [
      (
        tag: "v5.4.0-rc.1", title: "v5.4.0-rc.1 预发布",
        href: "\(canonicalReleases)/tag/v5.4.0-rc.1", contentHTML: ""
      ),
      (
        tag: "v5.2.1", title: "v5.2.1",
        href: "\(canonicalReleases)/tag/v5.2.1", contentHTML: "&lt;p&gt;旧小版本&lt;/p&gt;"
      ),
      (
        tag: "v5.3.0", title: "v5.3.0 新增更新提醒 \(fakeEmail)",
        href: validTagURL,
        contentHTML: "&lt;p&gt;支持免限流检测 &amp;amp; 联系 \(fakeEmail)&lt;/p&gt;"
      ),
    ])
    return (200, ["ETag": "W/\"atom-530\""], feed)
  }

  let out1 = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false, nowMs: now, stateURL: stateFile, transport: mock)
  }
  guard
    case .updateAvailable(let ver1, let tag1, let url1, let sum1, let st1) = out1
  else {
    preconditionFailure("Expected updateAvailable for v5.3.0 from releases.atom, got \(out1)")
  }
  precondition(
    ver1 == "5.3.0" && tag1 == "v5.3.0" && url1.absoluteString == validTagURL
      && sum1 == "v5.3.0 新增更新提醒" && st1.etag == "W/\"atom-530\"" && st1.lastError == nil)

  // Verify Atom HTML content summary fallback when title equals tag
  let htmlSummaryFeed = makeTestAtomFeed(entries: [
    (
      tag: "v5.3.2", title: "v5.3.2", href: "\(canonicalReleases)/tag/v5.3.2",
      contentHTML: "&lt;p&gt;修复代理限流 &amp;amp; 卡片对齐 \(fakeEmail)&lt;/p&gt;"
    )
  ])
  if case .stable(let hv, let ht, _, let hsum) = AppUpdateChecker.parseReleasesFeedData(
    htmlSummaryFeed)
  {
    precondition(hv == "5.3.2" && ht == "v5.3.2" && hsum == "修复代理限流 & 卡片对齐")
  } else {
    preconditionFailure("Expected HTML content summary extraction from Atom feed")
  }

  // Verify 0600 permissions, required schema keys & zero PII on disk
  let perms = (try? fm.attributesOfItem(atPath: stateFile.path)[.posixPermissions] as? Int) ?? 0
  precondition((perms & 0o777) == 0o600, "update-state.json must have 0600 permissions")
  let rawStateText = (try? String(contentsOf: stateFile, encoding: .utf8)) ?? ""
  precondition(!rawStateText.contains("@"), "update-state.json must never contain email PII")
  for requiredKey in [
    "schemaVersion", "etag", "checkedAtMs", "lastAttemptAtMs", "latestVersion", "releaseTag",
    "releaseURL", "releaseSummary", "dismissedVersion", "lastError",
  ] {
    precondition(
      rawStateText.contains("\"\(requiredKey)\""),
      "update-state.json missing required key \(requiredKey)")
  }

  // 24h cooldown check: auto check at +23h59m skips network; auto check at +24h01m sends If-None-Match -> 304 Not Modified
  mock.reset { _ in
    preconditionFailure("Auto check within 24h cooldown must not touch network")
  }
  let skipped24h = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false,
      nowMs: now + 24 * 3600_000 - 60_000, stateURL: stateFile, transport: mock)
  }
  if case .skippedCooldown = skipped24h {
    precondition(mock.recordedRequests.isEmpty)
  } else {
    preconditionFailure("Expected skippedCooldown within 24h")
  }

  let tAfter24h = now + 24 * 3600_000 + 60_000
  mock.reset { req in
    precondition(req.url == AppUpdateChecker.releasesFeedURL)
    precondition(req.value(forHTTPHeaderField: "If-None-Match") == "W/\"atom-530\"")
    return (304, ["ETag": "W/\"atom-530\""], Data())
  }
  let out304 = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false, nowMs: tAfter24h, stateURL: stateFile,
      transport: mock)
  }
  guard case .updateAvailable(let ver304, _, _, _, let st304) = out304 else {
    preconditionFailure("Expected 304 Not Modified to preserve cached v5.3.0 update")
  }
  precondition(
    ver304 == "5.3.0" && st304.checkedAtMs == tAfter24h && st304.lastAttemptAtMs == tAfter24h
      && mock.recordedRequests.count == 1)

  // Malicious href in Atom Feed must reject evil URL and sanitize to safe canonical tag URL (never evil host)
  mock.reset { _ in
    let feed = makeTestAtomFeed(entries: [
      (
        tag: "v5.3.1", title: "v5.3.1", href: "\(httpsPrefix)/evil.example.org/phish",
        contentHTML: ""
      )
    ])
    return (200, [:], feed)
  }
  let outMaliciousURL = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: true, nowMs: tAfter24h + 1000, stateURL: stateFile,
      transport: mock)
  }
  if case .updateAvailable(let vMal, _, let uMal, _, let stMal) = outMaliciousURL {
    let expectedSafeTag = "\(canonicalReleases)/tag/v5.3.1"
    precondition(
      vMal == "5.3.1" && uMal.absoluteString == expectedSafeTag
        && stMal.releaseURL == expectedSafeTag)
  } else {
    preconditionFailure("Expected updateAvailable with sanitized safe GitHub tag URL")
  }

  // Unit check: API Release JSON parser rejects draft/prerelease & sanitizes malicious html_url
  let evilAPIPayload = try! JSONSerialization.data(withJSONObject: [
    "tag_name": "v5.3.1", "html_url": "\(httpsPrefix)/evil.example.org/phish",
    "draft": false, "prerelease": false,
  ])
  if case .stable(let apiVer, _, let apiURL, _) = AppUpdateChecker.parseLatestReleaseData(
    evilAPIPayload)
  {
    precondition(apiVer == "5.3.1" && apiURL == canonicalReleases)
  } else {
    preconditionFailure("Expected API Release JSON parser to sanitize malicious html_url")
  }
  for nonStablePayload in [
    ["tag_name": "v5.9.0", "draft": true, "prerelease": false],
    ["tag_name": "v5.9.0", "draft": false, "prerelease": true],
    ["tag_name": "v5.9.0-rc.1", "draft": false, "prerelease": false],
  ] as [[String: Any]] {
    let data = try! JSONSerialization.data(withJSONObject: nonStablePayload)
    precondition(
      AppUpdateChecker.parseLatestReleaseData(data) == .ignoredNonStable,
      "Draft/prerelease must be ignored by API release parser")
  }

  // D) Fallback channels: releases.atom failure -> API /releases/latest (no Atom ETag leaked!) -> 404 => /tags?per_page=20
  let tagFallbackFile = tempRoot.appendingPathComponent("update-tags-fallback.json")
  mock.reset { req in
    if req.url == AppUpdateChecker.releasesFeedURL {
      return (502, [:], Data("bad gateway".utf8))
    }
    precondition(
      req.value(forHTTPHeaderField: "If-None-Match") == nil,
      "API fallback must never send Atom feed ETag")
    if req.url == AppUpdateChecker.latestReleaseAPIURL {
      return (404, [:], Data(#"{"message":"Not Found"}"#.utf8))
    }
    precondition(req.url == AppUpdateChecker.tagsAPIURL)
    let tagsPayload: [[String: Any]] = [
      ["name": "v5.11.0-rc.1"],
      ["name": "v5.2.1"],
      ["name": "docs-snapshot"],
      ["name": "v5.10.0"],
      ["name": "v5.3.0-beta.2"],
    ]
    return (200, ["ETag": "W/\"tags-510\""], try JSONSerialization.data(withJSONObject: tagsPayload))
  }
  let outTags = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false, nowMs: now, stateURL: tagFallbackFile,
      transport: mock)
  }
  guard case .updateAvailable(let tagVer, let rawTag, let tagPageURL, _, let tagSt) = outTags else {
    preconditionFailure("Expected fallback chain to find v5.10.0, got \(outTags)")
  }
  precondition(
    mock.recordedRequests.count == 3 && tagVer == "5.10.0" && rawTag == "v5.10.0"
      && tagPageURL.absoluteString == "\(canonicalReleases)/tag/v5.10.0" && tagSt.etag == nil)

  // E) Honest failure reporting (timeout, offline, 403/429 rate limit, malformed payload) + 1h failure backoff
  let errStateFile = tempRoot.appendingPathComponent("update-error.json")
  let failScenarios: [(UpdateCheckFailureKind, MockUpdateTransport.Handler)] = [
    (.timeout, { _ in throw URLError(.timedOut) }),
    (.offline, { _ in throw URLError(.notConnectedToInternet) }),
    (.rateLimited, { _ in (403, [:], Data(#"{"message":"API rate limit exceeded"}"#.utf8)) }),
    (.rateLimited, { _ in (429, [:], Data()) }),
    (.invalidPayload, { _ in (200, [:], Data("<html>blocked</html>".utf8)) }),
  ]
  var attemptClock = now
  for (expectedKind, handler) in failScenarios {
    attemptClock += 4000_000
    mock.reset(handler)
    let failOut = awaitOnMainRunLoop {
      await AppUpdateChecker.performCheck(
        currentVersion: "5.2.0", manual: true, nowMs: attemptClock, stateURL: errStateFile,
        transport: mock)
    }
    guard case .failed(let actualKind, let msg, let stFail) = failOut else {
      preconditionFailure("Failure \(expectedKind) must NEVER masquerade as upToDate: \(failOut)")
    }
    precondition(
      actualKind == expectedKind && !msg.isEmpty && stFail.lastError != nil
        && stFail.lastAttemptAtMs == attemptClock)
  }

  // Verify 1h failure backoff on auto check (59m skipped; manual check always bypasses)
  mock.reset { _ in
    preconditionFailure("Auto check within 1h failure backoff must not touch network")
  }
  let backoffSkipped = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false, nowMs: attemptClock + 59 * 60_000,
      stateURL: errStateFile, transport: mock)
  }
  if case .skippedCooldown = backoffSkipped {
    precondition(mock.recordedRequests.isEmpty)
  } else {
    preconditionFailure("Expected 1h failure backoff to skip auto check at +59m")
  }

  mock.reset { req in
    precondition(req.url == AppUpdateChecker.releasesFeedURL)
    let feed = makeTestAtomFeed(entries: [
      (tag: "v5.2.0", title: "v5.2.0", href: "\(canonicalReleases)/tag/v5.2.0", contentHTML: "")
    ])
    return (200, [:], feed)
  }
  // Manual check at +59m bypasses 1h failure backoff immediately
  let manualBypass = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: true, nowMs: attemptClock + 59 * 60_000,
      stateURL: errStateFile, transport: mock)
  }
  if case .upToDate(let curVer, let cleanSt) = manualBypass {
    precondition(curVer == "5.2.0" && cleanSt.lastError == nil && mock.recordedRequests.count == 1)
  } else {
    preconditionFailure("Expected manual check to bypass failure backoff and succeed")
  }

  // F) UsageViewModel integration: visibleUpdateVersion, tooltip, dismissAvailableUpdate, manual check on dismissed version & higher version re-appearance
  try? fm.removeItem(at: BridgePaths.updateStateURL)
  let liveVM = UsageViewModel(chromeBaseDir: mockChromeDir, appVersion: "5.2.0")
  var menuBarUpdateCount = 0
  liveVM.onMenuBarNeedsUpdate = { menuBarUpdateCount += 1 }
  precondition(liveVM.visibleUpdateVersion == nil && liveVM.updateNoticeText == nil)
  precondition(!liveVM.statusBarTooltipText.contains("可更新"))

  mock.reset { _ in
    let feed = makeTestAtomFeed(entries: [
      (tag: "v5.3.0", title: "v5.3.0 正式发布", href: validTagURL, contentHTML: "")
    ])
    return (200, ["ETag": "\"vm-530\""], feed)
  }
  let vmOut1 = awaitOnMainRunLoop {
    await liveVM.performManualUpdateCheck(transport: mock)
  }
  precondition(!liveVM.isCheckingUpdate)
  guard case .some(.updateAvailable(let vmVer1, _, _, _, _)) = vmOut1 else {
    preconditionFailure("Expected ViewModel manual check to find v5.3.0")
  }
  precondition(
    vmVer1 == "5.3.0" && liveVM.visibleUpdateVersion == "5.3.0"
      && liveVM.updateNoticeText == "发现新版本 v5.3.0"
      && liveVM.statusBarTooltipText.contains("可更新 v5.3.0")
      && menuBarUpdateCount >= 1)

  // Dismiss v5.3.0 -> Popover banner & tooltip clear, persisted on disk, but manual check STILL reports v5.3.0!
  liveVM.dismissAvailableUpdate()
  precondition(
    liveVM.visibleUpdateVersion == nil && liveVM.updateNoticeText == nil
      && liveVM.anyNewUpdateVersion == "5.3.0"
      && !liveVM.statusBarTooltipText.contains("可更新")
      && AppUpdateChecker.loadState().dismissedVersion == "5.3.0")

  let vmOutDismissedManual = awaitOnMainRunLoop {
    await liveVM.performManualUpdateCheck(transport: mock)
  }
  guard case .some(.updateAvailable(let vmVerStill, _, _, _, _)) = vmOutDismissedManual else {
    preconditionFailure("Manual check must still surface dismissed version v5.3.0")
  }
  precondition(
    vmVerStill == "5.3.0" && liveVM.visibleUpdateVersion == nil,
    "Manual check surfaces dismissed v5.3.0 in alert while keeping passive banner dismissed")

  // Higher version v5.4.0 arrives -> automatically re-appears!
  mock.reset { _ in
    let feed = makeTestAtomFeed(entries: [
      (
        tag: "v5.4.0", title: "v5.4.0", href: "\(canonicalReleases)/tag/v5.4.0", contentHTML: ""
      )
    ])
    return (200, ["ETag": "\"vm-540\""], feed)
  }
  _ = awaitOnMainRunLoop {
    await liveVM.performManualUpdateCheck(transport: mock)
  }
  precondition(
    liveVM.visibleUpdateVersion == "5.4.0"
      && liveVM.updateNoticeText == "发现新版本 v5.4.0"
      && liveVM.statusBarTooltipText.contains("可更新 v5.4.0"),
    "Newer version v5.4.0 must automatically restore update prompt after v5.3.0 was dismissed")

  // G) Hardening regressions: in-flight dismiss TOCTOU guard, uncached 304 rejection, XML depth isolation, HTML double-unescape guard & 1MB response cap
  // 1. Uncached HTTP 304 (when prev.etag == nil / checkedAtMs == 0) must NEVER masquerade as upToDate
  let uncached304File = tempRoot.appendingPathComponent("update-uncached-304.json")
  mock.reset { req in
    if req.url == AppUpdateChecker.releasesFeedURL {
      precondition(req.value(forHTTPHeaderField: "If-None-Match") == nil)
      return (304, [:], Data())
    }
    return (503, [:], Data())
  }
  let outUncached304 = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: true, nowMs: now, stateURL: uncached304File, transport: mock)
  }
  guard case .failed(let kind304, _, let stUncached) = outUncached304 else {
    preconditionFailure("Uncached 304 must never masquerade as upToDate: \(outUncached304)")
  }
  precondition(kind304 == .httpError && stUncached.checkedAtMs == 0)

  // 2. TOCTOU race guard: user dismisses v5.3.0 WHILE an HTTP check is in-flight -> must NOT clobber dismissedVersion
  let raceStateFile = tempRoot.appendingPathComponent("update-toctou.json")
  let initialOld = UpdateState(
    etag: "W/\"old-530\"", checkedAtMs: now - 25 * 3600_000, lastAttemptAtMs: now - 25 * 3600_000,
    latestVersion: "5.3.0", releaseTag: "v5.3.0", releaseURL: validTagURL, dismissedVersion: nil)
  AppUpdateChecker.saveState(initialOld, to: raceStateFile)
  mock.reset { _ in
    // Simulate user clicking dismiss (x) on v5.3.0 while the HTTP request is in flight!
    AppUpdateChecker.saveState(initialOld.withDismissedVersion("5.3.0"), to: raceStateFile)
    return (304, ["ETag": "W/\"old-530\""], Data())
  }
  let raceOut = awaitOnMainRunLoop {
    await AppUpdateChecker.performCheck(
      currentVersion: "5.2.0", manual: false, nowMs: now, stateURL: raceStateFile, transport: mock)
  }
  guard case .updateAvailable(_, _, _, _, let raceSt) = raceOut else {
    preconditionFailure("Expected renewed 304 state in TOCTOU test")
  }
  precondition(
    raceSt.dismissedVersion == "5.3.0"
      && AppUpdateChecker.loadState(from: raceStateFile).dismissedVersion == "5.3.0"
      && raceSt.availableNewVersion(currentVersion: "5.2.0", includeDismissed: false) == nil,
    "In-flight update check must preserve concurrent dismissedVersion written to disk")

  // 3. XML direct-child depth isolation & HTML entity non-double-unescaping
  let nestedXML = Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <entry>
        <id>tag:\(ghHost),2008:Repository/1487175092/v5.3.5</id>
        <link rel="alternate" type="text/html" href="\(canonicalReleases)/tag/v5.3.5"/>
        <title>v5.3.5</title>
        <author><name>bot</name><title>WRONG_NESTED_TITLE</title></author>
        <content type="html">&lt;p&gt;支持 &amp;amp;lt;tag&amp;amp;gt; &amp;mdash; 正常转义&lt;/p&gt;</content>
      </entry>
    </feed>
    """.utf8)
  if case .stable(let nv, let nt, _, let nsum) = AppUpdateChecker.parseReleasesFeedData(nestedXML) {
    precondition(
      nv == "5.3.5" && nt == "v5.3.5" && nsum == "支持 &lt;tag&gt; — 正常转义",
      "Nested <author><title> must not pollute entry title and &amp;lt; must not double-decode: got \(String(describing: nsum))")
  } else {
    preconditionFailure("Expected nested XML test to parse cleanly")
  }

  // 4. Response size cap (> 1 MB must return invalidPayload safely)
  let hugeData = Data(repeating: 0x20, count: AppUpdateChecker.maxResponseBytes + 1)
  if case .invalidPayload = AppUpdateChecker.parseReleasesFeedData(hugeData),
    case .invalidPayload = AppUpdateChecker.parseLatestReleaseData(hugeData),
    case .invalidPayload = AppUpdateChecker.parseTagsData(hugeData)
  {
    // Pass
  } else {
    preconditionFailure("Oversized remote payloads (> 1 MB) must be rejected as invalidPayload")
  }

  // Coexistence check in preview ViewModel: extension drift + new version simultaneously active
  let vmCoexist = UsageViewModel(
    previewSnapshot: UsageSnapshot(
      status: "ok", updatedAtMs: now - 20_000, lastAttemptAtMs: now - 20_000,
      cooldownUntilMs: 0, backoffUntilMs: 0, planTier: "ULTRA", items: activeItems,
      summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"),
    previewConnected: true, previewNowMs: now, previewExtVersion: "5.1.0",
    previewAppVersion: "5.2.0",
    previewUpdateState: UpdateState(
      checkedAtMs: now, lastAttemptAtMs: now, latestVersion: "5.3.0", releaseTag: "v5.3.0",
      releaseURL: validTagURL)
  )
  precondition(
    vmCoexist.hasExtensionVersionDrift && vmCoexist.visibleUpdateVersion == "5.3.0"
      && vmCoexist.extensionDriftNoticeText != nil && vmCoexist.updateNoticeText == "发现新版本 v5.3.0")
}
#endif
