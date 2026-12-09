import AppKit
import Darwin
import Foundation
import SwiftUI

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

    static func countdownText(item: QuotaItem, nowMs: Double, isRefreshing: Bool) -> String {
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

// MARK: - Profile-Isolated Reactive View Model (Zero Background Polling · 3-Dir kqueue)

@MainActor
final class UsageViewModel: ObservableObject {
    static let blockerErrorCodes: Set<String> = [
        "auth_required",
        "no_browser_window",
        "redirected_away",
        "script_inject_failed",
        "invalid_url",
    ]

    static let pendingAutoSyncTTLMs: Double = 65_000

    @Published var config: SharedConfig = .default
    @Published var profiles: [ChromeProfileInfo] = []
    @Published var activeProfile: ChromeProfileInfo? = nil
    @Published var snapshot: UsageSnapshot = .empty
    @Published var bridgeConnected: Bool = false
    @Published var isRefreshing: Bool = false
    @Published var showingRulesSheet: Bool = false
    @Published var nowMs: Double = Date().timeIntervalSince1970 * 1000
    @Published var copiedExtensionsURL: Bool = false
    @Published var copiedExtensionPath: Bool = false

    var pendingAutoSyncProfileDir: String? = nil
    var pendingAutoSyncDeadlineMs: Double = 0
    private var pendingAutoSyncStartedAtMs: Double = 0

    var onMenuBarNeedsUpdate: (() -> Void)?

    private var tickTimer: Timer?
    private var inFlightProfileDirs: Set<String> = []
    private var reloadDebounceItem: DispatchWorkItem?
    private var copiedURLResetItem: DispatchWorkItem?
    private var copiedPathResetItem: DispatchWorkItem?

    nonisolated(unsafe) private var stateDirSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var hostsDirSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var snapshotsDirSource: DispatchSourceFileSystemObject?

    private let ioQueue = DispatchQueue(label: "com.esmeralda.gemini-usage-menubar.io", qos: .userInitiated)
    private let previewMode: Bool
    private let chromeBaseDir: URL

    init(
        previewSnapshot: UsageSnapshot? = nil,
        previewConfig: SharedConfig? = nil,
        previewProfiles: [ChromeProfileInfo]? = nil,
        previewConnected: Bool = true,
        previewRefreshing: Bool = false,
        previewNowMs: Double? = nil
    ) {
        self.chromeBaseDir = ChromeProfileScanner.defaultChromeBaseDir
        if let previewSnapshot {
            let initialNow = previewNowMs ?? (Date().timeIntervalSince1970 * 1000)
            let cfg = previewConfig ?? .default
            self.previewMode = true
            self.config = cfg
            self.snapshot = previewSnapshot.sanitized(nowMs: initialNow)
            self.bridgeConnected = previewConnected
            self.isRefreshing = previewRefreshing
            self.nowMs = initialNow
            if let previewProfiles {
                self.profiles = previewProfiles
                self.activeProfile = previewProfiles.first(where: { $0.dir == cfg.activeProfileDir })
                    ?? previewProfiles.first
            } else {
                let single = ChromeProfileInfo(
                    dir: cfg.activeProfileDir,
                    displayName: cfg.activeProfileDir,
                    extensionInstalled: true,
                    isConnected: previewConnected
                )
                self.profiles = [single]
                self.activeProfile = single
            }
        } else {
            self.previewMode = false
            BridgePaths.ensureSecureStateDirs()
            self.config = SharedConfigStore.shared.load()
            reloadFromDisk()
            startDirectoryWatchers()
        }
    }

    /// Disk-backed testable initializer supporting isolated `chromeBaseDir` and optional watchers.
    init(chromeBaseDir: URL, enableWatchers: Bool = false) {
        self.chromeBaseDir = chromeBaseDir
        self.previewMode = false
        BridgePaths.ensureSecureStateDirs()
        self.config = SharedConfigStore.shared.load()
        reloadFromDisk()
        if enableWatchers {
            startDirectoryWatchers()
        }
    }

    deinit {
        stateDirSource?.cancel()
        hostsDirSource?.cancel()
        snapshotsDirSource?.cancel()
    }

    var activeProfileDisplayName: String {
        if let name = activeProfile?.displayName, !name.isEmpty {
            return name
        }
        return config.activeProfileDir
    }

    var effectiveProfileStatus: ChromeProfileStatus {
        if bridgeConnected {
            return .connected
        }
        if let activeProfile {
            return activeProfile.status
        }
        return .extensionMissing
    }

    var shouldShowActiveProfileChip: Bool {
        let installedCount = profiles.filter(\.extensionInstalled).count
        return installedCount > 1 || (activeProfile != nil && profiles.count > 1)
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

    var autoRefreshRuleValueText: String {
        config.autoRefreshMinutes == 0
            ? "仅手动刷新"
            : "超 \(config.autoRefreshMinutes) 分钟点开才刷"
    }

    var refreshButtonTooltip: String {
        config.autoRefreshMinutes == 0
            ? "手动刷新（已设为仅手动）"
            : "立即手动刷新（距上次满 \(config.autoRefreshMinutes) 分钟点开卡片才自动刷）"
    }

    /// Actionable single-line notice ONLY when connected and user action is required.
    /// Closed Chrome and missing extension states have dedicated native action rows in PopoverViews.
    var inlineNoticeText: String? {
        guard !isRefreshing, bridgeConnected, hasUserBlockerError else {
            return nil
        }
        switch snapshot.errorCode {
        case "auth_required":
            return "该 Chrome 账号尚未登录 Gemini，请打开原页登录"
        case "no_browser_window":
            return "请先打开该账号的 Chrome 窗口后再刷新"
        case "redirected_away":
            return "当前页面未停留在用量页，请点原页确认"
        case "script_inject_failed":
            return "扩展未能读取页面，请检查后重试"
        case "invalid_url":
            return "用量页地址异常，请点原页重新确认"
        default:
            return nil
        }
    }

    var emptyTransientHintText: String? {
        guard !isRefreshing, bridgeConnected, !snapshot.hasData, hasTransientError else {
            return nil
        }
        return "暂未同步到额度，可点右上角重试或查看原页"
    }

    private var syncAgePhrase: String {
        guard snapshot.updatedAtMs > 0 else { return "" }
        let sec = max(0, Int((nowMs - snapshot.updatedAtMs) / 1000.0))
        if sec < 45 { return "刚刚" }
        if sec < 3600 { return "\(max(1, sec / 60)) 分钟前" }
        if sec < 86400 { return "\(sec / 3600) 小时前" }
        return "\(sec / 86400) 天前"
    }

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
            if effectiveProfileStatus == .extensionMissing {
                return "待安装 Chrome 扩展"
            }
            if snapshot.hasData {
                return snapshot.updatedAtMs > 0 ? "\(normalSyncedFooterText) · 未打开" : "保留上次记录 · 未打开"
            }
            return "该账号 Chrome 未打开"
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
            return "正在通过当前 Chrome 账号静默同步最新额度"
        }
        if !bridgeConnected {
            if effectiveProfileStatus == .extensionMissing {
                return "当前 Chrome 账号「\(activeProfileDisplayName)」尚未安装或启用静默桥扩展（点击可查看同步规则）"
            }
            let syncedAt = snapshot.updatedAtMs > 0 ? "上次同步于 \(syncAgePhrase)" : "尚未同步额度快照"
            return "\(syncedAt) · 「\(activeProfileDisplayName)」Chrome 未打开，不会自动后台弹窗（点击可查看同步规则）"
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
            return "上次同步于 \(syncAgePhrase) · 已设为仅手动刷新（关窗零轮询，点右上角可随时手刷）"
        }
        let elapsedMs = nowMs - snapshot.updatedAtMs
        let intervalMs = Double(autoMin) * 60_000.0
        if elapsedMs < intervalMs {
            return "正常缓存中 · 超 \(autoMin) 分钟点开卡片才自动刷，关窗期间零后台轮询（点右上角可随时手刷）"
        }
        return "上次同步于 \(syncAgePhrase) · 已满 \(autoMin) 分钟开窗刷新阈值（点右上角可随时手刷）"
    }

    var statusDotColor: Color {
        if isRefreshing { return Color.accentColor }
        if !bridgeConnected { return Color.secondary.opacity(0.50) }
        if hasUserBlockerError { return Color.orange.opacity(0.88) }
        if hasTransientError || snapshot.anyExpired(at: nowMs) { return Color.secondary.opacity(0.58) }
        return Color.green
    }

    func requestShowRulesSheet() {
        showingRulesSheet = true
    }

    func notifyPopoverDidClose() {
        showingRulesSheet = false
    }

    /// Pure decision rule separating popover-open auto refresh (`manual: false`) from user click (`manual: true`).
    /// STRICT ZERO BACKGROUND POLLING: NEVER called by any background timer or wake notification.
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

    // MARK: - 3-Directory kqueue Watchers (stateDir, hostsDir, snapshotsDir)

    private func watchDirectory(_ url: URL) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .delete],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleDebouncedReloadFromDisk()
            }
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        src.resume()
        return src
    }

    private func startDirectoryWatchers() {
        stateDirSource?.cancel()
        hostsDirSource?.cancel()
        snapshotsDirSource?.cancel()
        BridgePaths.ensureSecureStateDirs()
        stateDirSource = watchDirectory(BridgePaths.stateDir)
        hostsDirSource = watchDirectory(BridgePaths.hostsDir)
        snapshotsDirSource = watchDirectory(BridgePaths.snapshotsDir)
    }

    private func scheduleDebouncedReloadFromDisk() {
        reloadDebounceItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.nowMs = Date().timeIntervalSince1970 * 1000
                self.reloadFromDisk()
                self.checkPendingAutoSyncOnHostConnect()
            }
        }
        reloadDebounceItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// UI-only 1s clock while popover is visible; added to `.common` run-loop mode so open menus never freeze countdowns.
    func startTicking() {
        guard !previewMode else { return }
        stopTicking()
        nowMs = Date().timeIntervalSince1970 * 1000
        reloadFromDisk()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.nowMs = Date().timeIntervalSince1970 * 1000
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// Updates clock and disk cache after macOS sleep wake WITHOUT triggering any background refresh.
    func handleSystemDidWake() {
        guard !previewMode else { return }
        nowMs = Date().timeIntervalSince1970 * 1000
        reloadFromDisk()
        onMenuBarNeedsUpdate?()
    }

    private func checkPendingAutoSyncOnHostConnect() {
        guard let pendingDir = pendingAutoSyncProfileDir else { return }
        if nowMs > pendingAutoSyncDeadlineMs {
            pendingAutoSyncProfileDir = nil
            pendingAutoSyncDeadlineMs = 0
            pendingAutoSyncStartedAtMs = 0
            return
        }
        guard pendingDir == config.activeProfileDir, bridgeConnected else { return }
        let startedAt = pendingAutoSyncStartedAtMs
        pendingAutoSyncProfileDir = nil
        pendingAutoSyncDeadlineMs = 0
        pendingAutoSyncStartedAtMs = 0
        // Give the just-opened usage tab a brief 2.5s window to deliver a passive snapshot without reloading it mid-load.
        // If no fresh passive snapshot arrived yet (even under autoRefreshMinutes == 0), trigger one explicit sync.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.config.activeProfileDir == pendingDir else { return }
            self.nowMs = Date().timeIntervalSince1970 * 1000
            self.reloadFromDisk()
            if self.snapshot.updatedAtMs < startedAt && self.shouldTriggerRefresh(manual: true) {
                self.requestRefreshIfAllowed(manual: true)
            }
        }
    }

    func reloadFromDisk() {
        guard !previewMode else { return }
        var changed = false

        var loadedCfg = SharedConfigStore.shared.load()
        let hosts = BridgePaths.liveHosts(nowMs: nowMs)
        let connectedDirs = Set(hosts.compactMap(\.profileDir))
        let scannedProfiles = ChromeProfileScanner.scanProfiles(
            chromeBaseDir: chromeBaseDir,
            connectedProfileDirs: connectedDirs,
            customProfiles: loadedCfg.customProfiles
        )

        let isProtectedActive = loadedCfg.customProfiles.contains(where: { $0.dir == loadedCfg.activeProfileDir })
            || pendingAutoSyncProfileDir == loadedCfg.activeProfileDir
        if !scannedProfiles.isEmpty,
           !isProtectedActive,
           !scannedProfiles.contains(where: { $0.dir == loadedCfg.activeProfileDir }) {
            let fallback = scannedProfiles.first(where: \.isConnected)
                ?? scannedProfiles.first(where: \.extensionInstalled)
                ?? scannedProfiles[0]
            loadedCfg.activeProfileDir = fallback.dir
            SharedConfigStore.shared.save(loadedCfg)
        }

        if loadedCfg != config {
            config = loadedCfg
            changed = true
        }

        if scannedProfiles != profiles {
            profiles = scannedProfiles
            changed = true
        }

        let activeDir = config.activeProfileDir
        let matchingSocket = hosts.first(where: { $0.profileDir == activeDir })?.socketPath
        let connected = (matchingSocket != nil)

        let resolvedActiveProfile = scannedProfiles.first(where: { $0.dir == activeDir })
            ?? ChromeProfileInfo(
                dir: activeDir,
                displayName: activeDir,
                extensionInstalled: connected,
                isConnected: connected
            )
        if resolvedActiveProfile != activeProfile {
            activeProfile = resolvedActiveProfile
            changed = true
        }

        if connected != bridgeConnected {
            bridgeConnected = connected
            changed = true
        }

        let refreshingActive = inFlightProfileDirs.contains(activeDir)
        if refreshingActive != isRefreshing {
            isRefreshing = refreshingActive
            changed = true
        }

        let installedDirs = scannedProfiles.filter(\.extensionInstalled).map(\.dir)
        let snapURL = BridgePaths.snapshotURL(for: activeDir, installedProfileDirs: installedDirs)
        if FileManager.default.fileExists(atPath: snapURL.path),
           let data = try? Data(contentsOf: snapURL),
           let decoded = try? JSONDecoder().decode(UsageSnapshot.self, from: data) {
            let clean = decoded.sanitized(nowMs: nowMs)
            if clean != snapshot {
                snapshot = clean
                changed = true
            }
        } else if snapshot != .empty {
            snapshot = .empty
            changed = true
        }

        if changed {
            onMenuBarNeedsUpdate?()
        }
    }

    // MARK: - User Actions (Profile Switching, Settings & Chrome Launching)

    func selectProfile(_ profileDir: String) {
        guard BridgePaths.safeProfileKey(profileDir) != nil else { return }
        if pendingAutoSyncProfileDir != profileDir {
            pendingAutoSyncProfileDir = nil
            pendingAutoSyncDeadlineMs = 0
        }

        var next = config
        next.activeProfileDir = profileDir
        config = next

        if previewMode {
            activeProfile = profiles.first(where: { $0.dir == profileDir })
            bridgeConnected = activeProfile?.isConnected ?? false
            onMenuBarNeedsUpdate?()
            return
        }

        SharedConfigStore.shared.save(next)
        nowMs = Date().timeIntervalSince1970 * 1000
        reloadFromDisk()
        onMenuBarNeedsUpdate?()

        // NEVER auto-launch Chrome if closed; ONLY refresh if already connected and due.
        if bridgeConnected && shouldTriggerRefresh(manual: false) {
            requestRefreshIfAllowed(manual: false)
        }
    }

    func addCustomProfile(dir: String, displayName: String) {
        let trimmedDir = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty, BridgePaths.safeProfileKey(trimmedDir) != nil else { return }
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmedName.isEmpty ? trimmedDir : trimmedName

        var next = config
        var list = next.customProfiles.filter { $0.dir != trimmedDir }
        list.append(CustomChromeProfile(dir: trimmedDir, displayName: label))
        next.customProfiles = SharedConfig.normalizeCustomProfiles(list)
        next.activeProfileDir = trimmedDir
        config = next

        if !previewMode {
            SharedConfigStore.shared.save(next)
            nowMs = Date().timeIntervalSince1970 * 1000
            reloadFromDisk()
        }
        onMenuBarNeedsUpdate?()
    }

    func renameActiveProfile(displayName: String) {
        let activeDir = config.activeProfileDir
        guard BridgePaths.safeProfileKey(activeDir) != nil else { return }
        let cleaned = ChromeProfileScanner.sanitizeDisplayName(displayName)

        var next = config
        var list = next.customProfiles.filter { $0.dir != activeDir }
        if !cleaned.isEmpty {
            list.append(CustomChromeProfile(dir: activeDir, displayName: cleaned))
        }
        next.customProfiles = SharedConfig.normalizeCustomProfiles(list)
        config = next

        if !previewMode {
            SharedConfigStore.shared.save(next)
            nowMs = Date().timeIntervalSince1970 * 1000
            reloadFromDisk()
        }
        onMenuBarNeedsUpdate?()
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

    func requestRefreshIfAllowed(manual: Bool = false) {
        guard !previewMode else { return }
        nowMs = Date().timeIntervalSince1970 * 1000
        reloadFromDisk()

        let activeDir = config.activeProfileDir
        guard let socketPath = BridgePaths.socketForProfile(activeDir) else {
            bridgeConnected = false
            onMenuBarNeedsUpdate?()
            return
        }
        bridgeConnected = true
        guard shouldTriggerRefresh(manual: manual) else { return }

        inFlightProfileDirs.insert(activeDir)
        isRefreshing = true
        onMenuBarNeedsUpdate?()

        let payloadLine = #"{"cmd":"refresh"}"#

        ioQueue.async { [weak self] in
            _ = UnixSocketClient.sendLine(payloadLine, socketPath: socketPath, timeoutSec: 20)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightProfileDirs.remove(activeDir)
                self.isRefreshing = self.inFlightProfileDirs.contains(self.config.activeProfileDir)
                self.nowMs = Date().timeIntervalSince1970 * 1000
                self.reloadFromDisk()
                self.onMenuBarNeedsUpdate?()
            }
        }
    }

    func openActiveProfileUsageInChrome() {
        if !previewMode {
            nowMs = Date().timeIntervalSince1970 * 1000
            reloadFromDisk()
        }

        let activeDir = config.activeProfileDir

        // Whenever the active profile is not yet connected (whether .chromeClosed or .extensionMissing),
        // ALWAYS attach a 60s local-only #gum_bind=<nonce> fragment (never sent to Google servers).
        // This guarantees zero chicken-and-egg deadlock when onboarding a 2nd Chrome Profile!
        if !bridgeConnected {
            let now = Date().timeIntervalSince1970 * 1000
            pendingAutoSyncProfileDir = activeDir
            pendingAutoSyncStartedAtMs = now
            pendingAutoSyncDeadlineMs = now + Self.pendingAutoSyncTTLMs
            if !previewMode, let nonce = BridgePaths.writePendingBind(profileDir: activeDir, ttlSec: 60) {
                let bindURL = "\(SharedConfig.canonicalUsageURLString)#gum_bind=\(nonce)"
                ChromeLauncher.openInChrome(profileDir: activeDir, urlString: bindURL)
                return
            }
        }

        ChromeLauncher.openInChrome(
            profileDir: activeDir,
            urlString: SharedConfig.canonicalUsageURLString
        )
    }

    func openExtensionsOnboardingInActiveProfile() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("chrome://extensions", forType: .string)
        copiedExtensionsURL = true
        copiedURLResetItem?.cancel()
        let resetItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.copiedExtensionsURL = false
            }
        }
        copiedURLResetItem = resetItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: resetItem)

        ChromeLauncher.openInChrome(profileDir: config.activeProfileDir, urlString: nil)
    }

    func openExtensionFolder() {
        let folderURL = BridgePaths.extensionDirURL
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(folderURL.path, forType: .string)
        copiedExtensionPath = true
        copiedPathResetItem?.cancel()
        let resetItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.copiedExtensionPath = false
            }
        }
        copiedPathResetItem = resetItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: resetItem)

        NSWorkspace.shared.activateFileViewerSelecting([folderURL])
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
    }
}
