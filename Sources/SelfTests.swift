import Darwin
import Foundation

// MARK: - Built-In Swift Self-Test (--self-test · v4.4.0 Modular Contract)

@MainActor
func runSwiftSelfTests() {
    let now = Date().timeIntervalSince1970 * 1000
    let fm = FileManager.default
    let myPid = ProcessInfo.processInfo.processIdentifier
    let shortTag = String(UUID().uuidString.lowercased().prefix(8))
    let shortTmpBase = fm.isWritableFile(atPath: "/tmp")
        ? URL(fileURLWithPath: "/tmp", isDirectory: true)
        : fm.temporaryDirectory

    let tempRoot = shortTmpBase.appendingPathComponent("gum-\(myPid)-\(shortTag)", isDirectory: true)
    let mockStateDir = tempRoot.appendingPathComponent("s", isDirectory: true)
    let mockChromeDir = tempRoot.appendingPathComponent("c", isDirectory: true)

    try? fm.createDirectory(at: mockStateDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: mockChromeDir, withIntermediateDirectories: true)

    let previousCustomStateDir = BridgePaths.customStateDir
    BridgePaths.customStateDir = mockStateDir
    defer {
        BridgePaths.customStateDir = previousCustomStateDir
        try? fm.removeItem(at: tempRoot)
    }

    // -------------------------------------------------------------------------
    // Test 1: Snapshot invariants (duplicate collapse, windowKind arbitration,
    //         items.count <= 2, summaryLines stripped, exact hour countdown)
    // -------------------------------------------------------------------------
    let dupSnap = UsageSnapshot(
        schemaVersion: 3, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
        items: [
            QuotaItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
            QuotaItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
        ],
        summaryLines: ["发起新对话", "私密标题"], errorCode: nil, errorText: nil, source: "silent_tab"
    ).sanitized(nowMs: now)

    precondition(dupSnap.items.count == 1, "Expected duplicate rows to collapse to 1")
    precondition(dupSnap.items[0].canonicalKind == "current", "Expected legacy <6h weekly row to repair to current")
    precondition(dupSnap.summaryLines.isEmpty, "Expected summaryLines stripped when items exist")

    let conflictSnap = UsageSnapshot(
        schemaVersion: 5, status: "ok", updatedAtMs: now, lastAttemptAtMs: now,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
        items: [
            QuotaItem(windowKind: "weekly", label: "每周用量", percent: 20, valueKind: "used", resetText: "周一 06:00 重置", resetAtMs: now + 4 * 86400_000),
            QuotaItem(windowKind: "weekly", label: "每周用量", percent: 3, valueKind: "used", resetText: "重置时间：15:42", resetAtMs: now + 3 * 3600_000),
            QuotaItem(windowKind: "current", label: "当前用量", percent: 99, valueKind: "used", resetText: "重置时间：18:00", resetAtMs: now + 5 * 3600_000),
        ],
        summaryLines: ["不应保留"], errorCode: nil, errorText: nil, source: "silent_tab"
    ).sanitized(nowMs: now)

    precondition(conflictSnap.items.count == 2, "Expected strictly <= 2 items")
    precondition(conflictSnap.items[0].canonicalKind == "current" && conflictSnap.items[0].percent == 3, "Shorter reset must be current")
    precondition(conflictSnap.items[1].canonicalKind == "weekly" && conflictSnap.items[1].percent == 20, "Longer reset must be weekly")
    precondition(Set(conflictSnap.items.map(\.id)).count == 2, "ForEach IDs must be strictly unique")
    precondition(conflictSnap.summaryLines.isEmpty, "summaryLines must be empty when structured items exist")

    let exactTwoHours = QuotaItem(windowKind: "current", label: "当前用量", percent: 10, valueKind: "used", resetText: "", resetAtMs: now + 7205_000)
    let cdText = TimeFormatterHelper.countdownText(item: exactTwoHours, nowMs: now, isRefreshing: false)
    precondition(cdText.hasPrefix("2 小时后重置"), "Unexpected countdown formatting: \(cdText)")

    // -------------------------------------------------------------------------
    // Test 2: v4 -> v5 SharedConfig migration & v5 defaults
    // -------------------------------------------------------------------------
    let freshDefault = SharedConfig.default
    precondition(freshDefault.schemaVersion == 5, "Default schemaVersion must be 5")
    precondition(freshDefault.activeProfileDir == "Default", "Default activeProfileDir must be Default")
    precondition(freshDefault.autoRefreshMinutes == 10, "Default autoRefreshMinutes must be 10")
    precondition(freshDefault.cooldownSec == 60, "Default cooldownSec must be 60")
    precondition(freshDefault.metricMode == "remaining", "Default metricMode must be remaining")
    precondition(freshDefault.menuBarStyle == "sparkle_only", "Default v5 menuBarStyle must be sparkle_only")
    precondition(SharedConfig.canonicalUsageURLString == "https://gemini.google.com/usage", "Canonical URL must be strictly /usage")

    let legacyV4JSON = """
    {
      "schemaVersion": 4,
      "targetURL": "https://gemini.google.com/u/2/usage?pli=1",
      "metricMode": "used",
      "menuBarStyle": "sparkle_percent",
      "cooldownSec": 90,
      "autoRefreshMinutes": 15
    }
    """.data(using: .utf8)!
    guard let migratedV5 = SharedConfigStore.decodeAndValidate(from: legacyV4JSON) else {
        preconditionFailure("Expected legacy v4 config.json to migrate seamlessly to v5")
    }
    precondition(migratedV5.schemaVersion == 5, "Migrated config must upgrade schemaVersion to 5")
    precondition(migratedV5.activeProfileDir == "Default", "Migrated config without activeProfileDir must default to Default")
    precondition(migratedV5.autoRefreshMinutes == 15, "Must preserve autoRefreshMinutes")
    precondition(migratedV5.cooldownSec == 90, "Must preserve cooldownSec")
    precondition(migratedV5.metricMode == "used", "Must preserve metricMode")
    precondition(migratedV5.menuBarStyle == "sparkle_percent", "Must preserve sparkle_percent from v4 config")

    let reEncodedData = try! JSONEncoder().encode(migratedV5)
    let reEncodedText = String(data: reEncodedData, encoding: .utf8) ?? ""
    precondition(!reEncodedText.contains("targetURL"), "v5 encoded config.json must drop legacy targetURL")

    // -------------------------------------------------------------------------
    // Test 3: BridgePaths.safeProfileKey traversal & invalid character rejection
    // -------------------------------------------------------------------------
    precondition(BridgePaths.safeProfileKey("Default") == "Default", "Default must map to Default")
    precondition(BridgePaths.safeProfileKey("Profile 1") == "Profile_1", "Spaces must normalize to underscore")
    precondition(BridgePaths.safeProfileKey("Profile 12") == "Profile_12", "Multi-digit profile must normalize")
    precondition(BridgePaths.safeProfileKey("Work-Profile.2") == "Work-Profile.2", "Allowed punctuation must pass")
    for invalidProfile in ["", ".", "..", "../Default", "Default/../Evil", "a..b", "Profile/1", "Profile\\1", "Profile$1", "配置1"] {
        precondition(BridgePaths.safeProfileKey(invalidProfile) == nil, "Expected safeProfileKey to reject \(invalidProfile)")
    }

    // -------------------------------------------------------------------------
    // Test 4: ChromeProfileScanner on temp mock Chrome dir
    //         (zero email/gaia_id reading, ephemeral skip, enabled vs disabled vs missing)
    // -------------------------------------------------------------------------
    let localStateJSON = """
    {
      "profile": {
        "info_cache": {
          "Default": {
            "is_ephemeral": false,
            "name": " 用户1 ",
            "gaia_name": "Gaia备用名",
            "user_name": "private-alpha@example.com",
            "gaia_id": "1098765432101"
          },
          "Profile 1": {
            "is_ephemeral": false,
            "name": "   ",
            "gaia_name": " - ",
            "user_name": "private-beta@example.com",
            "gaia_id": "1098765432102"
          },
          "Profile 2": {
            "is_ephemeral": false,
            "name": "01",
            "gaia_name": "",
            "user_name": "private-gamma@example.com",
            "gaia_id": "1098765432103"
          },
          "Profile 3": {
            "is_ephemeral": false,
            "name": "",
            "gaia_name": "",
            "user_name": "private-delta@example.com",
            "gaia_id": "1098765432104"
          },
          "Profile 4": {
            "is_ephemeral": false,
            "name": "禁用原因组"
          },
          "Guest Profile": {
            "is_ephemeral": true,
            "name": "访客",
            "user_name": "guest@example.com"
          }
        }
      }
    }
    """
    try! localStateJSON.data(using: .utf8)!.write(to: mockChromeDir.appendingPathComponent("Local State"))

    func writeProfilePrefs(dir: String, fileName: String, json: String) {
        let pDir = mockChromeDir.appendingPathComponent(dir, isDirectory: true)
        try! fm.createDirectory(at: pDir, withIntermediateDirectories: true)
        try! json.data(using: .utf8)!.write(to: pDir.appendingPathComponent(fileName))
    }

    // Default: enabled in Secure Preferences (state = 1, disable_reasons = [])
    writeProfilePrefs(
        dir: "Default",
        fileName: "Secure Preferences",
        json: #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":[]}}}}"#
    )
    // Profile 1: enabled in Preferences (state = 1, disable_reasons absent), Secure Preferences exists without ext entry
    writeProfilePrefs(
        dir: "Profile 1",
        fileName: "Secure Preferences",
        json: #"{"protection":{"macs":{}}}"#
    )
    writeProfilePrefs(
        dir: "Profile 1",
        fileName: "Preferences",
        json: #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1}}}}"#
    )
    // Profile 2: missing extension entry
    writeProfilePrefs(
        dir: "Profile 2",
        fileName: "Preferences",
        json: #"{"extensions":{"settings":{"other_ext_id":{"state":1}}}}"#
    )
    // Profile 3: disabled via state = 0
    writeProfilePrefs(
        dir: "Profile 3",
        fileName: "Preferences",
        json: #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":0,"disable_reasons":[]}}}}"#
    )
    // Profile 4: disabled via non-empty disable_reasons
    writeProfilePrefs(
        dir: "Profile 4",
        fileName: "Secure Preferences",
        json: #"{"extensions":{"settings":{"nnicicidikekpkldgibphoolhpaaegjg":{"state":1,"disable_reasons":[1]}}}}"#
    )

    let scanned = ChromeProfileScanner.scanProfiles(
        chromeBaseDir: mockChromeDir,
        connectedProfileDirs: ["Default"]
    )
    precondition(scanned.count == 5, "Expected 5 non-ephemeral profiles, got \(scanned.count)")
    precondition(!scanned.contains(where: { $0.dir == "Guest Profile" }), "Ephemeral profile must be skipped")

    let byDir = Dictionary(uniqueKeysWithValues: scanned.map { ($0.dir, $0) })
    precondition(byDir["Default"]?.displayName == "用户1", "Must prefer trimmed name")
    precondition(byDir["Default"]?.extensionInstalled == true, "Default extension must be enabled")
    precondition(byDir["Default"]?.status == .connected, "Default status must be .connected")

    precondition(byDir["Profile 1"]?.displayName == "-", "Empty name must fall back to trimmed gaia_name")
    precondition(byDir["Profile 1"]?.extensionInstalled == true, "Profile 1 extension must be enabled via Preferences fallback")
    precondition(byDir["Profile 1"]?.status == .chromeClosed, "Profile 1 status must be .chromeClosed")

    precondition(byDir["Profile 2"]?.displayName == "01", "Profile 2 displayName must be 01")
    precondition(byDir["Profile 2"]?.extensionInstalled == false && byDir["Profile 2"]?.status == .extensionMissing, "Missing ext must be .extensionMissing")

    precondition(byDir["Profile 3"]?.displayName == "Profile 3", "Empty name & gaia_name must fall back to dir")
    precondition(byDir["Profile 3"]?.extensionInstalled == false && byDir["Profile 3"]?.status == .extensionMissing, "state == 0 must be treated as not enabled")

    precondition(byDir["Profile 4"]?.extensionInstalled == false && byDir["Profile 4"]?.status == .extensionMissing, "Non-empty disable_reasons must be treated as disabled")

    let dumpedProfiles = String(describing: scanned)
    precondition(!dumpedProfiles.contains("@example.com") && !dumpedProfiles.contains("109876543210"), "Scanner must NEVER read or expose user_name / gaia_id")

    // Verify submenu entries: connected/installed first, separator, then extensionMissing
    let menuEntries = MenuTitleFormatter.buildProfileMenuEntries(profiles: scanned, activeProfileDir: "Default")
    precondition(
        menuEntries.first == .item(dir: "Default", title: "用户1（已连接）", isChecked: true),
        "Unexpected first profile menu entry: \(String(describing: menuEntries.first))"
    )
    precondition(
        menuEntries.contains(.item(dir: "Profile 1", title: "-（未打开）", isChecked: false)),
        "Expected '-（未打开）' in profile menu"
    )
    precondition(menuEntries.contains(.separator), "Expected separator between installed and missing-extension profiles")
    precondition(
        menuEntries.contains(.item(dir: "Profile 2", title: "01（未安装扩展）", isChecked: false)),
        "Expected '01（未安装扩展）' in profile menu"
    )

    // -------------------------------------------------------------------------
    // Test 5: ChromeLauncher.launchArguments pure helper
    // -------------------------------------------------------------------------
    let argsUsage = ChromeLauncher.launchArguments(
        profileDir: "Profile 1",
        urlString: "https://gemini.google.com/usage"
    )
    precondition(
        argsUsage == ["--profile-directory=Profile 1", "https://gemini.google.com/usage"],
        "Unexpected ChromeLauncher arguments: \(argsUsage)"
    )

    // -------------------------------------------------------------------------
    // Test 6: Legacy snapshot.json one-time lazy migration, per-profile snapshot
    //         isolation, pending-bind.json (0600 + 32 hex), and socketForProfile isolation
    // -------------------------------------------------------------------------
    BridgePaths.ensureSecureStateDirs()
    let encoder = JSONEncoder()

    let legacyDefaultSnap = UsageSnapshot(
        schemaVersion: 4, status: "ok", updatedAtMs: now - 30_000, lastAttemptAtMs: now - 30_000,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
        items: [QuotaItem(windowKind: "current", label: "当前用量", percent: 12, valueKind: "used", resetText: "重置时间：20:00", resetAtMs: now + 3600_000)],
        summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
    )
    try! encoder.encode(legacyDefaultSnap).write(to: BridgePaths.legacySnapshotURL)

    // Profile 1 must NOT steal Default's legacy snapshot when both Default & Profile 1 have extension installed
    let p1SnapURL = BridgePaths.snapshotURL(for: "Profile 1", installedProfileDirs: ["Default", "Profile 1"])
    precondition(!fm.fileExists(atPath: p1SnapURL.path), "Non-Default profile must NOT steal legacy snapshot.json")
    precondition(fm.fileExists(atPath: BridgePaths.legacySnapshotURL.path), "Legacy snapshot.json must remain untouched for Default")

    // Default migrates legacy snapshot.json once and deletes legacy snapshot.json
    let defSnapURL = BridgePaths.snapshotURL(for: "Default", installedProfileDirs: ["Default", "Profile 1"])
    precondition(fm.fileExists(atPath: defSnapURL.path), "Default snapshot must exist after lazy migration")
    precondition(!fm.fileExists(atPath: BridgePaths.legacySnapshotURL.path), "Legacy snapshot.json must be removed after one-time migration")

    // Seed distinct Profile 1 snapshot (PRO, 77% used) and verify disk-backed ViewModel profile isolation
    let profile1Snap = UsageSnapshot(
        schemaVersion: 5, status: "ok", updatedAtMs: now - 120_000, lastAttemptAtMs: now - 120_000,
        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", profileDir: "Profile 1", planTier: "PRO",
        items: [QuotaItem(windowKind: "current", label: "当前用量", percent: 77, valueKind: "used", resetText: "重置时间：21:00", resetAtMs: now + 7200_000)],
        summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
    )
    BridgePaths.writeSecureFileAtomic(data: try! encoder.encode(profile1Snap), to: p1SnapURL)

    // Create a local Unix socket bound to current PID for "Default" (handling Seatbelt EPERM cleanly)
    let sockURL = BridgePaths.stateDir.appendingPathComponent("bridge-\(myPid).sock")
    let hostRecordDefault = HostRecord(
        connected: true,
        pid: myPid,
        profileDir: "Default",
        socketPath: sockURL.standardizedFileURL.path,
        updatedAtMs: now
    )
    let unboundHostRecord = HostRecord(
        connected: true,
        pid: myPid,
        profileDir: nil,
        socketPath: sockURL.standardizedFileURL.path,
        updatedAtMs: now + 100
    )

    // Pure selector MUST strictly match profileDir and NEVER route to unbound or other profile sockets
    precondition(
        BridgePaths.selectSocketForProfile("Default", from: [unboundHostRecord, hostRecordDefault]) == sockURL.standardizedFileURL.path,
        "selectSocketForProfile(Default) must resolve Default's bound socket"
    )
    precondition(
        BridgePaths.selectSocketForProfile("Profile 1", from: [unboundHostRecord, hostRecordDefault]) == nil,
        "selectSocketForProfile(Profile 1) must NEVER route to Default's or unbound socket"
    )
    precondition(
        BridgePaths.selectSocketForProfile("../Default", from: [hostRecordDefault]) == nil,
        "selectSocketForProfile must reject traversal paths"
    )

    let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var socketBoundLive = false
    if listenFD >= 0 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sockBytes = sockURL.standardizedFileURL.path.utf8CString
        let maxSunLen = MemoryLayout.size(ofValue: addr.sun_path)
        precondition(sockBytes.count <= maxSunLen, "Temp socket path too long for sockaddr_un")
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxSunLen) { dest in
                for i in 0..<sockBytes.count { dest[i] = sockBytes[i] }
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bindRC == 0 {
            _ = Darwin.listen(listenFD, 1)
            socketBoundLive = true
        } else {
            precondition(errno == EPERM, "Unexpected AF_UNIX bind error (errno=\(errno))")
        }
    }
    defer {
        if listenFD >= 0 { Darwin.close(listenFD) }
        try? fm.removeItem(at: sockURL)
    }

    let hostFileURL = BridgePaths.hostsDir.appendingPathComponent("host-\(myPid).json")
    BridgePaths.writeSecureFileAtomic(data: try! encoder.encode(hostRecordDefault), to: hostFileURL)

    if socketBoundLive {
        precondition(
            BridgePaths.socketForProfile("Default") == sockURL.standardizedFileURL.path,
            "socketForProfile(Default) must resolve bound live socket"
        )
        precondition(
            BridgePaths.socketForProfile("Profile 1") == nil,
            "socketForProfile(Profile 1) must NEVER route to Default's socket"
        )
    }

    let badPathRes = UnixSocketClient.sendLine("{}", socketPath: "/tmp/evil.sock")
    precondition(badPathRes == .failure(.invalidPath), "UnixSocketClient must reject socket outside stateDir")

    // Verify writePendingBind permissions (0600) and 32-char lowercase hex nonce
    guard let nonce = BridgePaths.writePendingBind(profileDir: "Profile 1", ttlSec: 45) else {
        preconditionFailure("writePendingBind failed")
    }
    precondition(
        nonce.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil,
        "Expected 32-char lowercase hex nonce, got \(nonce)"
    )
    let bindPerms = (try? fm.attributesOfItem(atPath: BridgePaths.pendingBindURL.path)[.posixPermissions] as? Int) ?? 0
    precondition((bindPerms & 0o777) == 0o600, "pending-bind.json must have 0600 permissions, got \(String(bindPerms, radix: 8))")

    // Disk-backed ViewModel switching profiles cleanly without auto-launching Chrome or cross-contaminating snapshots
    let diskVM = UsageViewModel(chromeBaseDir: mockChromeDir, enableWatchers: false)
    precondition(diskVM.config.activeProfileDir == "Default", "Initial profile must be Default")
    if socketBoundLive {
        precondition(diskVM.bridgeConnected == true && diskVM.effectiveProfileStatus == .connected, "Default must be .connected")
    } else {
        precondition(diskVM.effectiveProfileStatus == .chromeClosed, "Default without bound socket must be .chromeClosed")
    }
    precondition(diskVM.snapshot.planTier == "ULTRA" && diskVM.snapshot.items.first?.percent == 12, "Default must load 12% ULTRA snapshot")
    precondition(diskVM.shouldShowActiveProfileChip == true, "2+ installed profiles must show header profile chip")

    diskVM.selectProfile("Profile 1")
    precondition(diskVM.config.activeProfileDir == "Profile 1", "Active profile must switch to Profile 1")
    precondition(diskVM.bridgeConnected == false && diskVM.effectiveProfileStatus == .chromeClosed, "Profile 1 must be .chromeClosed")
    precondition(diskVM.snapshot.planTier == "PRO" && diskVM.snapshot.items.first?.percent == 77, "Profile 1 must load its own 77% PRO cached snapshot")

    diskVM.selectProfile("Profile 2")
    precondition(diskVM.bridgeConnected == false && diskVM.effectiveProfileStatus == .extensionMissing, "Profile 2 must be .extensionMissing")
    precondition(!diskVM.snapshot.hasData, "Profile 2 without snapshot must show empty snapshot")

    // -------------------------------------------------------------------------
    // Test 7: Zero-background-polling shouldTriggerRefresh, honest Chinese wording,
    //         and UI model states (.connected / .chromeClosed / .extensionMissing)
    // -------------------------------------------------------------------------
    let activeItems = [
        QuotaItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now + 3600_000),
        QuotaItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 3 * 86400_000),
    ]
    let cfg10 = SharedConfig(autoRefreshMinutes: 10)

    let vmAt5Min = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "ok", updatedAtMs: now - 5 * 60_000, lastAttemptAtMs: now - 5 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(!vmAt5Min.shouldTriggerRefresh(manual: false), "5 min < 10 min: must NOT auto-refresh on popover open")
    precondition(vmAt5Min.shouldTriggerRefresh(manual: true), "Manual click outside cooldown: MUST allow refresh")
    precondition(vmAt5Min.footerStatusText == "5 分钟前同步", "Expected '5 分钟前同步', got: \(vmAt5Min.footerStatusText)")
    precondition(vmAt5Min.autoRefreshRuleValueText == "超 10 分钟点开才刷", "Honest wording mismatch: \(vmAt5Min.autoRefreshRuleValueText)")
    precondition(
        vmAt5Min.refreshButtonTooltip == "立即手动刷新（距上次满 10 分钟点开卡片才自动刷）",
        "Honest tooltip mismatch: \(vmAt5Min.refreshButtonTooltip)"
    )

    let vmAt10Min = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "ok", updatedAtMs: now - 10 * 60_000, lastAttemptAtMs: now - 10 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfg10,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(vmAt10Min.shouldTriggerRefresh(manual: false), "10 min >= 10 min threshold: MUST auto-refresh on popover open")

    let expiredItems = [
        QuotaItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now - 1_000),
        QuotaItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 3 * 86400_000),
    ]
    let cfgManualOnly = SharedConfig(autoRefreshMinutes: 0)
    let vmManualOnly = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "ok", updatedAtMs: now - 60 * 60_000, lastAttemptAtMs: now - 60 * 60_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
            items: expiredItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: cfgManualOnly,
        previewConnected: true,
        previewNowMs: now
    )
    precondition(!vmManualOnly.shouldTriggerRefresh(manual: false), "autoRefreshMinutes == 0 must NEVER auto-refresh")
    precondition(vmManualOnly.shouldTriggerRefresh(manual: true), "autoRefreshMinutes == 0 must allow manual refresh")
    precondition(vmManualOnly.autoRefreshRuleValueText == "仅手动刷新", "Unexpected manual-only rule value text")
    precondition(vmManualOnly.refreshButtonTooltip == "手动刷新（已设为仅手动）", "Unexpected manual-only tooltip")

    let transientStaleVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "stale_error", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 10_000,
            cooldownUntilMs: now + 50_000, backoffUntilMs: now + 50_000, accountPath: "/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: "parse_timeout", errorText: "未检测到额度数字", source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(transientStaleVM.inlineNoticeText == nil, "Transient parse_timeout must NEVER show InlineNoticeCallout")
    precondition(transientStaleVM.footerStatusText == "5 分钟前 · 本次未更新", "Expected honest unupdated footer")

    let authBlockerVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "stale_error", updatedAtMs: now - 600_000, lastAttemptAtMs: now - 8_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
            items: activeItems, summaryLines: [], errorCode: "auth_required", errorText: "需要登录", source: "silent_tab"
        ),
        previewConnected: true,
        previewNowMs: now
    )
    precondition(authBlockerVM.inlineNoticeText != nil, "Actionable auth_required must show InlineNoticeCallout")

    let closedCachedVM = UsageViewModel(
        previewSnapshot: UsageSnapshot(
            schemaVersion: 5, status: "ok", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 300_000,
            cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "PRO",
            items: activeItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
        ),
        previewConfig: SharedConfig(activeProfileDir: "Profile 1"),
        previewProfiles: scanned,
        previewConnected: false,
        previewNowMs: now
    )
    precondition(closedCachedVM.effectiveProfileStatus == .chromeClosed, "Expected .chromeClosed UI state")
    precondition(closedCachedVM.snapshot.items.count == 2, "Closed Chrome state must retain cached quota bars")
    precondition(!closedCachedVM.shouldTriggerRefresh(manual: true), "Closed Chrome state must not attempt refresh")

    let missingExtVM = UsageViewModel(
        previewSnapshot: .empty,
        previewConfig: SharedConfig(activeProfileDir: "Profile 2"),
        previewProfiles: scanned,
        previewConnected: false,
        previewNowMs: now
    )
    precondition(missingExtVM.effectiveProfileStatus == .extensionMissing, "Expected .extensionMissing UI state")
    precondition(missingExtVM.activeProfileDisplayName == "01", "Expected activeProfileDisplayName == 01")

    // -------------------------------------------------------------------------
    // Test 8: macOS App Data Protection fallback (unreadable Local State ->
    //         chrome-profiles-cache.json + customProfiles) & concise menu copy
    // -------------------------------------------------------------------------
    let unreadableChromeDir = tempRoot.appendingPathComponent("UnreadableChrome", isDirectory: true)
    let mockCacheURL = tempRoot.appendingPathComponent("chrome-profiles-cache.json")
    let cacheJSON = """
    {
      "schemaVersion": 5,
      "updatedAtMs": 1796783000000,
      "profiles": [
        { "dir": "Default", "displayName": "用户1", "extensionInstalled": true },
        { "dir": "Profile 2", "displayName": "-", "extensionInstalled": false }
      ]
    }
    """
    try! cacheJSON.data(using: .utf8)!.write(to: mockCacheURL)
    let fallbackScanned = ChromeProfileScanner.scanProfiles(
        chromeBaseDir: unreadableChromeDir,
        connectedProfileDirs: ["Default"],
        customProfiles: [CustomChromeProfile(dir: "Profile 9", displayName: "工作")],
        cacheURL: mockCacheURL
    )
    precondition(fallbackScanned.count == 3, "Expected 3 profiles via cache + customProfiles fallback, got \(fallbackScanned.count)")
    let fbDefault = fallbackScanned.first(where: { $0.dir == "Default" })!
    precondition(fbDefault.displayName == "用户1" && fbDefault.status == .connected, "Cached Default must resolve connected with displayName 用户1")
    let fbCustom = fallbackScanned.first(where: { $0.dir == "Profile 9" })!
    precondition(fbCustom.displayName == "工作" && fbCustom.status == .extensionMissing, "Custom profile must merge cleanly")

    let presetTitles = MenuTitleFormatter.autoRefreshPresets.map(\.title)
    precondition(presetTitles == ["5 分钟", "10 分钟（默认）", "15 分钟", "30 分钟", "仅手动"], "Submenu labels must stay concise: \(presetTitles)")

    // -------------------------------------------------------------------------
    // Test 9: First-principles Chrome default-name priority (`is_using_default_name`),
    //         Swift email stripping firewall & duplicate-name disambiguation
    // -------------------------------------------------------------------------
    let defaultNameChromeDir = tempRoot.appendingPathComponent("DefaultNameChrome", isDirectory: true)
    try! fm.createDirectory(at: defaultNameChromeDir, withIntermediateDirectories: true)
    let defaultNameLocalState = """
    {
      "profile": {
        "info_cache": {
          "Default": {
            "name": "用户1",
            "gaia_name": "Main Studio",
            "is_using_default_name": true,
            "is_ephemeral": false
          },
          "Profile 1": {
            "name": "个人账号",
            "gaia_name": "Ignored Gaia",
            "is_using_default_name": false,
            "is_ephemeral": false
          },
          "Profile 2": {
            "name": "alice@example.com",
            "gaia_name": "个人账号",
            "is_using_default_name": false,
            "is_ephemeral": false
          }
        }
      }
    }
    """
    try! defaultNameLocalState.data(using: .utf8)!.write(to: defaultNameChromeDir.appendingPathComponent("Local State"))
    let defaultNameScanned = ChromeProfileScanner.scanProfiles(chromeBaseDir: defaultNameChromeDir)
    let dnDefault = defaultNameScanned.first(where: { $0.dir == "Default" })!
    let dnProf1 = defaultNameScanned.first(where: { $0.dir == "Profile 1" })!
    let dnProf2 = defaultNameScanned.first(where: { $0.dir == "Profile 2" })!
    precondition(dnDefault.displayName == "Main Studio", "is_using_default_name=true must prefer gaia_name over placeholder 用户1, got \(dnDefault.displayName)")
    precondition(dnProf1.displayName == "个人账号", "is_using_default_name=false must preserve custom profile name, got \(dnProf1.displayName)")
    precondition(dnProf2.displayName == "个人账号" && !dnProf2.displayName.contains("@"), "Swift scanner must strip email from name and fall back safely, got \(dnProf2.displayName)")

    let dupEntries = MenuTitleFormatter.buildProfileMenuEntries(profiles: defaultNameScanned, activeProfileDir: "Default")
    let dupTitles = dupEntries.compactMap { entry -> String? in
        if case let .item(_, title, _) = entry { return title }
        return nil
    }
    precondition(dupTitles.contains("个人账号 (Profile 1)（未安装扩展）"), "Duplicate displayName must disambiguate with Profile 1: \(dupTitles)")
    precondition(dupTitles.contains("个人账号 (Profile 2)（未安装扩展）"), "Duplicate displayName must disambiguate with Profile 2: \(dupTitles)")
    precondition(dupTitles.contains("Main Studio（未安装扩展）"), "Unique displayName must NOT append dir suffix: \(dupTitles)")

    print("SWIFT_SELF_TEST: ALL_PASSED (v4.4.0 modular architecture: v4->v5 config migration + zero-PII ChromeProfileScanner + is_using_default_name priority + AppData cache fallback + concise menu + per-profile isolation + zero background polling)")
}
