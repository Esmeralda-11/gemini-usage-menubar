import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Concise Countdown & Relative Sync Time Formatters (2 Unified Helpers)

@MainActor
enum TimeFormatterHelper {
  private static let hhmmFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "HH:mm"
    return f
  }()

  static func countdownText(item: QuotaItem, nowMs: Double, isRefreshing: Bool) -> String {
    guard let resetAtMs = item.resetAtMs, resetAtMs > 0 else { return item.resetText }
    let target = Date(timeIntervalSince1970: resetAtMs / 1000.0)
    let now = Date(timeIntervalSince1970: nowMs / 1000.0)
    let cal = Calendar.current
    let clockStr = hhmmFormatter.string(from: target)
    let clock: String
    if cal.isDate(target, inSameDayAs: now) {
      clock = clockStr
    } else if let tmr = cal.date(byAdding: .day, value: 1, to: now),
      cal.isDate(target, inSameDayAs: tmr)
    {
      clock = "明天 \(clockStr)"
    } else {
      let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
      let w = cal.component(.weekday, from: target)
      clock = "\((1..<names.count).contains(w) ? names[w] : "") \(clockStr)"
    }
    let diffSec = Int((resetAtMs - nowMs) / 1000.0)
    if diffSec <= 0 {
      return isRefreshing ? "已过 \(clock) 重置时刻 · 正在确认新周期" : "已过 \(clock) 重置时刻 · 点击刷新确认"
    }
    let d = diffSec / 86400
    let h = (diffSec % 86400) / 3600
    let m = (diffSec % 3600) / 60
    if d > 0 { return h > 0 ? "\(d) 天 \(h) 小时后重置 · \(clock)" : "\(d) 天后重置 · \(clock)" }
    if h > 0 { return m > 0 ? "\(h) 小时 \(m) 分后重置 · \(clock)" : "\(h) 小时后重置 · \(clock)" }
    return "\(max(1, m)) 分钟后重置 · \(clock)"
  }

  static func relativeAgePhrase(updatedAtMs: Double, nowMs: Double, justThresholdSec: Int = 45)
    -> String
  {
    guard updatedAtMs > 0 else { return "" }
    let sec = max(0, Int((nowMs - updatedAtMs) / 1000.0))
    if sec < justThresholdSec { return "刚刚" }
    if sec < 3600 { return "\(max(1, sec / 60)) 分钟前" }
    return sec < 86400 ? "\(sec / 3600) 小时前" : "\(sec / 86400) 天前"
  }
}

// MARK: - Profile-Isolated Reactive ViewModel (Zero Background Polling · 3-Dir kqueue)

@MainActor
final class UsageViewModel: ObservableObject {
  static let fallbackAppVersion = "5.2.0"
  static var bundleShortVersion: String {
    let raw =
      (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return raw.isEmpty ? fallbackAppVersion : raw
  }
  static let blockerErrorCodes: Set<String> = [
    "auth_required", "no_browser_window", "redirected_away", "script_inject_failed", "invalid_url",
  ]
  static let pendingAutoSyncTTLMs: Double = 65_000

  let appShortVersion: String
  @Published var config: SharedConfig = .default
  @Published var profiles: [ChromeProfileInfo] = []
  @Published var activeProfile: ChromeProfileInfo? = nil
  @Published var snapshot: UsageSnapshot = .empty
  @Published var updateState: UpdateState = .empty
  @Published var isCheckingUpdate = false
  @Published var bridgeConnected = false
  @Published var connectedExtVersion: String? = nil
  @Published var isRefreshing = false
  @Published var showingRulesSheet = false
  @Published var nowMs: Double = Date().timeIntervalSince1970 * 1000
  @Published var copiedExtensionsURL = false
  @Published var copiedExtensionPath = false

  var pendingAutoSyncProfileDir: String? = nil, pendingAutoSyncDeadlineMs: Double = 0
  private var pendingAutoSyncStartedAtMs: Double = 0
  var onMenuBarNeedsUpdate: (() -> Void)?

  private var tickTimer: Timer?, inFlightProfileDirs: Set<String> = []
  private var inFlightUpdateTask: Task<UpdateCheckOutcome, Never>? = nil
  private var reloadDebounceItem: DispatchWorkItem?, copiedURLResetItem: DispatchWorkItem?,
    copiedPathResetItem: DispatchWorkItem?
  nonisolated(unsafe) private var stateDirSource: DispatchSourceFileSystemObject?
  nonisolated(unsafe) private var hostsDirSource: DispatchSourceFileSystemObject?
  nonisolated(unsafe) private var snapshotsDirSource: DispatchSourceFileSystemObject?

  private let ioQueue = DispatchQueue(
    label: "com.esmeralda.gemini-usage-menubar.io", qos: .userInitiated, attributes: .concurrent)
  private let previewMode: Bool, chromeBaseDir: URL

  init(
    previewSnapshot: UsageSnapshot? = nil, previewConfig: SharedConfig? = nil,
    previewProfiles: [ChromeProfileInfo]? = nil, previewConnected: Bool = true,
    previewRefreshing: Bool = false, previewNowMs: Double? = nil,
    previewExtVersion: String? = nil, previewAppVersion: String? = nil,
    previewUpdateState: UpdateState? = nil
  ) {
    self.chromeBaseDir = ChromeProfileScanner.defaultChromeBaseDir
    self.appShortVersion = previewAppVersion ?? Self.bundleShortVersion
    if let previewSnapshot {
      let t = previewNowMs ?? (Date().timeIntervalSince1970 * 1000)
      let cfg = previewConfig ?? .default
      self.previewMode = true
      self.config = cfg
      self.snapshot = previewSnapshot.sanitized(nowMs: t)
      self.updateState = (previewUpdateState ?? .empty).sanitized()
      self.bridgeConnected = previewConnected
      self.connectedExtVersion = previewExtVersion
      self.isRefreshing = previewRefreshing
      self.nowMs = t
      if let previewProfiles {
        self.profiles = previewProfiles
        self.activeProfile =
          previewProfiles.first { $0.dir == cfg.activeProfileDir } ?? previewProfiles.first
      } else {
        let single = ChromeProfileInfo(
          dir: cfg.activeProfileDir, displayName: cfg.activeProfileDir, extensionInstalled: true,
          isConnected: previewConnected)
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

  init(chromeBaseDir: URL, appVersion: String? = nil, enableWatchers: Bool = false) {
    self.chromeBaseDir = chromeBaseDir
    self.appShortVersion = appVersion ?? Self.bundleShortVersion
    self.previewMode = false
    BridgePaths.ensureSecureStateDirs()
    self.config = SharedConfigStore.shared.load()
    reloadFromDisk()
    if enableWatchers { startDirectoryWatchers() }
  }

  deinit {
    stateDirSource?.cancel()
    hostsDirSource?.cancel()
    snapshotsDirSource?.cancel()
  }

  var activeProfileDisplayName: String {
    (activeProfile?.displayName).flatMap { $0.isEmpty ? nil : $0 } ?? config.activeProfileDir
  }
  var effectiveProfileStatus: ChromeProfileStatus {
    bridgeConnected ? .connected : (activeProfile?.status ?? .extensionMissing)
  }
  var shouldShowActiveProfileChip: Bool {
    profiles.filter(\.extensionInstalled).count > 1 || (activeProfile != nil && profiles.count > 1)
  }

  var cooldownRemainingSec: Int {
    let diff = (max(snapshot.cooldownUntilMs, snapshot.backoffUntilMs) - nowMs) / 1000.0
    return diff > 0 ? Int(ceil(diff)) : 0
  }
  var isInErrorBackoff: Bool { snapshot.backoffUntilMs > nowMs && snapshot.errorCode != nil }
  var isErrorSnapshot: Bool { snapshot.status == "stale_error" || snapshot.status == "error" }
  var hasUserBlockerError: Bool {
    bridgeConnected && isErrorSnapshot
      && (snapshot.errorCode.map(Self.blockerErrorCodes.contains) ?? false)
  }
  var hasTransientError: Bool { bridgeConnected && isErrorSnapshot && !hasUserBlockerError }

  var hasExtensionVersionDrift: Bool {
    guard bridgeConnected, let extVer = connectedExtVersion else { return false }
    return SemanticVersion.isOlder(extVer, than: appShortVersion)
  }
  var extensionDriftNoticeText: String? {
    hasExtensionVersionDrift ? "扩展仍为旧版，请在 Chrome 扩展页点 ↻ 刷新" : nil
  }

  var visibleUpdateVersion: String? {
    updateState.availableNewVersion(currentVersion: appShortVersion, includeDismissed: false)
  }
  var anyNewUpdateVersion: String? {
    updateState.availableNewVersion(currentVersion: appShortVersion, includeDismissed: true)
  }
  var visibleUpdateReleaseURL: URL {
    AppUpdateChecker.validatedReleaseURL(updateState.releaseURL)
  }
  var visibleUpdateSummary: String? {
    visibleUpdateVersion != nil ? updateState.releaseSummary : nil
  }
  var updateNoticeText: String? {
    visibleUpdateVersion.map { "发现新版本 v\($0)" }
  }
  var statusBarTooltipText: String {
    let tag = shouldShowActiveProfileChip ? "「\(activeProfileDisplayName)」 · " : ""
    let statusPart = bridgeConnected ? relativeUpdatedText : footerStatusText
    let updatePart = visibleUpdateVersion.map { " · 可更新 v\($0)" } ?? ""
    return "Gemini 用量（\(tag)\(statusPart)\(updatePart) · 左键查看 · 右键设置）"
  }

  var cooldownProgress: Double {
    guard cooldownRemainingSec > 0 else { return 0 }
    let total =
      isInErrorBackoff
      ? max(
        60.0,
        (snapshot.backoffUntilMs - snapshot.lastAttemptAtMs) > 0
          ? (snapshot.backoffUntilMs - snapshot.lastAttemptAtMs) / 1000.0 : 180.0)
      : Double(max(30, config.cooldownSec))
    return min(1.0, max(0.05, Double(cooldownRemainingSec) / total))
  }

  var cooldownTooltip: String {
    let s = cooldownRemainingSec
    let span = (s / 60) > 0 ? "\(s / 60)分\(s % 60)秒" : "\(s)秒"
    return (hasUserBlockerError && isInErrorBackoff)
      ? "保护退避中 · \(span)后可重试" : "冷却保护中 · \(span)后可再次刷新"
  }

  var autoRefreshRuleValueText: String {
    config.autoRefreshMinutes == 0 ? "仅手动刷新" : "超 \(config.autoRefreshMinutes) 分钟点开才刷"
  }
  var refreshButtonTooltip: String {
    config.autoRefreshMinutes == 0
      ? "手动刷新（已设为仅手动）" : "立即手动刷新（距上次满 \(config.autoRefreshMinutes) 分钟点开卡片才自动刷）"
  }

  var inlineNoticeText: String? {
    guard !isRefreshing, bridgeConnected, hasUserBlockerError else { return nil }
    return switch snapshot.errorCode {
    case "auth_required": "该 Chrome 账号尚未登录 Gemini，请打开原页登录"
    case "no_browser_window": "请先打开该账号的 Chrome 窗口后再刷新"
    case "redirected_away": "当前页面未停留在用量页，请点原页确认"
    case "script_inject_failed": "扩展未能读取页面，请检查后重试"
    case "invalid_url": "用量页地址异常，请点原页重新确认"
    default: nil
    }
  }

  var emptyTransientHintText: String? {
    guard !isRefreshing, bridgeConnected, !snapshot.hasData, hasTransientError else { return nil }
    if snapshot.errorCode == "spa_loading_timeout" {
      return "后台页面加载较慢，稍后重试或点原页查看"
    }
    return "暂未同步到额度，可点右上角重试或查看原页"
  }

  private var syncedText: String {
    let a = TimeFormatterHelper.relativeAgePhrase(
      updatedAtMs: snapshot.updatedAtMs, nowMs: nowMs, justThresholdSec: 45)
    return a.isEmpty ? "尚未同步" : "\(a)同步"
  }
  private var unupdatedText: String {
    let a = TimeFormatterHelper.relativeAgePhrase(
      updatedAtMs: snapshot.updatedAtMs, nowMs: nowMs, justThresholdSec: 60)
    return a.isEmpty ? "保留上次记录 · 本次未更新" : "\(a) · 本次未更新"
  }

  var relativeUpdatedText: String {
    snapshot.updatedAtMs > 0
      ? ((hasTransientError || hasUserBlockerError) ? unupdatedText : syncedText) : "尚未同步"
  }

  var footerStatusText: String {
    if isRefreshing { return "正在静默同步…" }
    if !bridgeConnected {
      if effectiveProfileStatus == .extensionMissing { return "待安装 Chrome 扩展" }
      return snapshot.hasData
        ? (snapshot.updatedAtMs > 0 ? "\(syncedText) · 未打开" : "保留上次记录 · 未打开") : "该账号 Chrome 未打开"
    }
    if hasTransientError { return snapshot.hasData ? unupdatedText : "暂未同步" }
    if hasUserBlockerError { return snapshot.hasData ? unupdatedText : "同步未完成" }
    return snapshot.hasData ? (snapshot.updatedAtMs > 0 ? syncedText : "保留上次记录") : syncedText
  }

  var footerTooltipText: String {
    if isRefreshing { return "正在通过当前 Chrome 账号静默同步最新额度" }
    let a45 = TimeFormatterHelper.relativeAgePhrase(
      updatedAtMs: snapshot.updatedAtMs, nowMs: nowMs, justThresholdSec: 45)
    let a60 = TimeFormatterHelper.relativeAgePhrase(
      updatedAtMs: snapshot.updatedAtMs, nowMs: nowMs, justThresholdSec: 60)
    if !bridgeConnected {
      if effectiveProfileStatus == .extensionMissing {
        return "当前 Chrome 账号「\(activeProfileDisplayName)」尚未安装或启用静默桥扩展（点击可查看同步规则）"
      }
      return
        "\(a45.isEmpty ? "尚未同步额度快照" : "上次同步于 \(a45)") · 「\(activeProfileDisplayName)」Chrome 未打开，不会自动后台弹窗（点击可查看同步规则）"
    }
    if let blocker = inlineNoticeText {
      return a60.isEmpty ? blocker : "上次成功同步于 \(a60) · \(blocker)"
    }
    if hasTransientError {
      if snapshot.errorCode == "spa_loading_timeout" {
        let slowHint = "后台页面加载较慢，稍后重试或点原页查看"
        return a60.isEmpty ? slowHint : "上次成功同步于 \(a60) · \(slowHint)"
      }
      let brief: String =
        switch snapshot.errorCode {
        case "parse_timeout", "timeout": "刚才尝试同步超时"
        case "upstream_error", "rate_limited": "刚才页面暂时限流"
        case "network_error": "刚才网络连接波动"
        case "extension_error", "tab_closed": "刚才后台标签页同步中断"
        default: "刚才尝试同步未完成"
        }
      let retry = cooldownRemainingSec > 0 ? "冷却结束后点右上角可重试" : "点右上角可重试"
      return a60.isEmpty ? "\(brief)（\(retry)，或点右下角查看原页）" : "上次成功同步于 \(a60) · \(brief)（\(retry)）"
    }
    guard !a45.isEmpty else { return "尚未同步额度快照 · 点右上角可立即同步（点击可查看同步规则）" }
    if config.autoRefreshMinutes == 0 { return "上次同步于 \(a45) · 已设为仅手动刷新（关窗零轮询，点右上角可随时手刷）" }
    return (nowMs - snapshot.updatedAtMs) < Double(config.autoRefreshMinutes) * 60_000.0
      ? "正常缓存中 · 超 \(config.autoRefreshMinutes) 分钟点开卡片才自动刷，关窗期间零后台轮询（点右上角可随时手刷）"
      : "上次同步于 \(a45) · 已满 \(config.autoRefreshMinutes) 分钟开窗刷新阈值（点右上角可随时手刷）"
  }

  var statusDotColor: Color {
    if isRefreshing { return .accentColor }
    if !bridgeConnected { return .secondary.opacity(0.50) }
    if hasUserBlockerError { return .orange.opacity(0.88) }
    return (hasTransientError || snapshot.anyExpired(at: nowMs)) ? .secondary.opacity(0.58) : .green
  }

  func shouldTriggerRefresh(manual: Bool) -> Bool {
    guard bridgeConnected, !isRefreshing, cooldownRemainingSec == 0 else { return false }
    if manual { return true }
    guard config.autoRefreshMinutes > 0 else { return false }
    if !snapshot.hasData || snapshot.anyExpired(at: nowMs) || snapshot.updatedAtMs <= 0 {
      return true
    }
    return (nowMs - snapshot.updatedAtMs) >= Double(config.autoRefreshMinutes) * 60_000.0
  }

  private func watchDirectory(_ url: URL) -> DispatchSourceFileSystemObject? {
    let fd = Darwin.open(url.path, O_EVTONLY)
    guard fd >= 0 else { return nil }
    let src = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .rename, .extend, .delete], queue: .main)
    src.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.scheduleDebouncedReload() }
    }
    src.setCancelHandler { Darwin.close(fd) }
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

  private func scheduleDebouncedReload() {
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

  func startTicking() {
    guard !previewMode else { return }
    stopTicking()
    nowMs = Date().timeIntervalSince1970 * 1000
    reloadFromDisk()
    let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in self?.nowMs = Date().timeIntervalSince1970 * 1000 }
    }
    RunLoop.main.add(t, forMode: .common)
    tickTimer = t
  }
  func stopTicking() {
    tickTimer?.invalidate()
    tickTimer = nil
  }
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
    let scanned = ChromeProfileScanner.scanProfiles(
      chromeBaseDir: chromeBaseDir, connectedProfileDirs: Set(hosts.compactMap(\.profileDir)),
      customProfiles: loadedCfg.customProfiles)

    let protected =
      loadedCfg.customProfiles.contains { $0.dir == loadedCfg.activeProfileDir }
      || pendingAutoSyncProfileDir == loadedCfg.activeProfileDir
    if !scanned.isEmpty, !protected,
      !scanned.contains(where: { $0.dir == loadedCfg.activeProfileDir })
    {
      loadedCfg.activeProfileDir =
        (scanned.first(where: \.isConnected) ?? scanned.first(where: \.extensionInstalled)
        ?? scanned[0]).dir
      SharedConfigStore.shared.save(loadedCfg)
    }
    if loadedCfg != config {
      config = loadedCfg
      changed = true
    }
    if scanned != profiles {
      profiles = scanned
      changed = true
    }

    let activeDir = config.activeProfileDir
    let activeHost = hosts.first { $0.profileDir == activeDir }
    let connected = activeHost != nil
    let liveExtVer = activeHost?.extVersion
    let resolved =
      scanned.first { $0.dir == activeDir }
      ?? ChromeProfileInfo(
        dir: activeDir, displayName: activeDir, extensionInstalled: connected,
        isConnected: connected)
    if resolved != activeProfile {
      activeProfile = resolved
      changed = true
    }
    if connected != bridgeConnected {
      bridgeConnected = connected
      changed = true
    }
    if liveExtVer != connectedExtVersion {
      connectedExtVersion = liveExtVer
      changed = true
    }
    let activeRef = inFlightProfileDirs.contains(activeDir)
    if activeRef != isRefreshing {
      isRefreshing = activeRef
      changed = true
    }

    let snapURL = BridgePaths.snapshotURL(
      for: activeDir, installedProfileDirs: scanned.filter(\.extensionInstalled).map(\.dir))
    if let decoded = BridgePaths.readJSON(UsageSnapshot.self, from: snapURL) {
      let clean = decoded.sanitized(nowMs: nowMs)
      if clean != snapshot {
        snapshot = clean
        changed = true
      }
    } else if snapshot != .empty {
      snapshot = .empty
      changed = true
    }
    let loadedUpdate = AppUpdateChecker.loadState()
    if loadedUpdate != updateState {
      updateState = loadedUpdate
      changed = true
    }
    if changed { onMenuBarNeedsUpdate?() }
  }

  func selectProfile(_ dir: String) {
    guard BridgePaths.safeProfileKey(dir) != nil else { return }
    if pendingAutoSyncProfileDir != dir {
      pendingAutoSyncProfileDir = nil
      pendingAutoSyncDeadlineMs = 0
    }
    config.activeProfileDir = dir
    if previewMode {
      activeProfile = profiles.first { $0.dir == dir }
      bridgeConnected = activeProfile?.isConnected ?? false
      if !bridgeConnected { connectedExtVersion = nil }
      onMenuBarNeedsUpdate?()
      return
    }
    SharedConfigStore.shared.save(config)
    nowMs = Date().timeIntervalSince1970 * 1000
    reloadFromDisk()
    onMenuBarNeedsUpdate?()
    if bridgeConnected && shouldTriggerRefresh(manual: false) {
      requestRefreshIfAllowed(manual: false)
    }
  }

  func addCustomProfile(dir: String, displayName: String) {
    let d = dir.trimmingCharacters(in: .whitespacesAndNewlines)
    let n = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !d.isEmpty, BridgePaths.safeProfileKey(d) != nil else { return }
    config.customProfiles = SharedConfig.normalizeCustomProfiles(
      config.customProfiles.filter { $0.dir != d } + [
        CustomChromeProfile(dir: d, displayName: n.isEmpty ? d : n)
      ])
    config.activeProfileDir = d
    if !previewMode {
      SharedConfigStore.shared.save(config)
      nowMs = Date().timeIntervalSince1970 * 1000
      reloadFromDisk()
    }
    onMenuBarNeedsUpdate?()
  }

  func renameActiveProfile(displayName: String) {
    let d = config.activeProfileDir
    let clean = ChromeProfileScanner.sanitizeDisplayName(displayName)
    guard BridgePaths.safeProfileKey(d) != nil else { return }
    var list = config.customProfiles.filter { $0.dir != d }
    if !clean.isEmpty { list.append(CustomChromeProfile(dir: d, displayName: clean)) }
    config.customProfiles = SharedConfig.normalizeCustomProfiles(list)
    if !previewMode {
      SharedConfigStore.shared.save(config)
      nowMs = Date().timeIntervalSince1970 * 1000
      reloadFromDisk()
    }
    onMenuBarNeedsUpdate?()
  }

  func toggleMetricMode() {
    config.metricMode = (config.metricMode == "used") ? "remaining" : "used"
    if !previewMode { SharedConfigStore.shared.save(config) }
    onMenuBarNeedsUpdate?()
  }
  func toggleMenuBarStyle() {
    config.menuBarStyle =
      (config.menuBarStyle == "sparkle_only") ? "sparkle_percent" : "sparkle_only"
    if !previewMode { SharedConfigStore.shared.save(config) }
    onMenuBarNeedsUpdate?()
  }
  func setAutoRefreshMinutes(_ m: Int) {
    config.autoRefreshMinutes = SharedConfig.normalizeAutoRefreshMinutes(m)
    if !previewMode { SharedConfigStore.shared.save(config) }
    onMenuBarNeedsUpdate?()
  }

  func requestRefreshIfAllowed(manual: Bool = false) {
    guard !previewMode else { return }
    nowMs = Date().timeIntervalSince1970 * 1000
    reloadFromDisk()
    let activeDir = config.activeProfileDir
    guard let sock = BridgePaths.socketForProfile(activeDir) else {
      bridgeConnected = false
      onMenuBarNeedsUpdate?()
      return
    }
    bridgeConnected = true
    guard shouldTriggerRefresh(manual: manual) else { return }
    inFlightProfileDirs.insert(activeDir)
    isRefreshing = true
    onMenuBarNeedsUpdate?()
    ioQueue.async { [weak self] in
      _ = UnixSocketClient.sendLine(
        #"{"cmd":"refresh"}"#, socketPath: sock, timeoutSec: UnixSocketClient.defaultTimeoutSec)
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
    let d = config.activeProfileDir
    if !bridgeConnected {
      let now = Date().timeIntervalSince1970 * 1000
      pendingAutoSyncProfileDir = d
      pendingAutoSyncStartedAtMs = now
      pendingAutoSyncDeadlineMs = now + Self.pendingAutoSyncTTLMs
      if !previewMode, let nonce = BridgePaths.writePendingBind(profileDir: d, ttlSec: 60) {
        ChromeLauncher.openInChrome(
          profileDir: d, urlString: "\(SharedConfig.canonicalUsageURLString)#gum_bind=\(nonce)")
        return
      }
    }
    ChromeLauncher.openInChrome(profileDir: d, urlString: SharedConfig.canonicalUsageURLString)
  }

  func openExtensionsOnboardingInActiveProfile() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString("chrome://extensions", forType: .string)
    copiedExtensionsURL = true
    copiedURLResetItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated { self?.copiedExtensionsURL = false }
    }
    copiedURLResetItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    ChromeLauncher.openInChrome(profileDir: config.activeProfileDir, urlString: nil)
  }

  func openExtensionFolder() {
    let folder = BridgePaths.extensionDirURL
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(folder.path, forType: .string)
    copiedExtensionPath = true
    copiedPathResetItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated { self?.copiedExtensionPath = false }
    }
    copiedPathResetItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    NSWorkspace.shared.activateFileViewerSelecting([folder])
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?
      .activate()
  }

  func dismissAvailableUpdate() {
    guard let ver = visibleUpdateVersion else { return }
    let next = updateState.withDismissedVersion(ver)
    updateState = next
    if !previewMode { AppUpdateChecker.saveState(next) }
    onMenuBarNeedsUpdate?()
  }

  func openUpdateReleasePage(url: URL? = nil) {
    let target = AppUpdateChecker.validatedReleaseURL(
      (url ?? visibleUpdateReleaseURL).absoluteString)
    NSWorkspace.shared.open(target)
  }

  private func applyUpdateCheckOutcome(_ outcome: UpdateCheckOutcome) {
    switch outcome {
    case .skippedCooldown(let st), .upToDate(_, let st), .failed(_, _, let st),
      .updateAvailable(_, _, _, _, let st):
      let mergedDismissed = AppUpdateChecker.mergeDismissedVersion(
        current: updateState.dismissedVersion, incoming: st.dismissedVersion)
      let merged =
        (mergedDismissed == st.dismissedVersion)
        ? st : st.withDismissedVersion(mergedDismissed)
      if merged != st && !previewMode {
        AppUpdateChecker.saveState(merged)
      }
      if merged != updateState {
        updateState = merged
        onMenuBarNeedsUpdate?()
      }
    }
  }

  func triggerSilentUpdateCheckIfNeeded(
    transport: any UpdateHTTPTransport = URLSessionUpdateTransport.shared
  ) {
    guard !previewMode, inFlightUpdateTask == nil else { return }
    let curNow = Date().timeIntervalSince1970 * 1000
    nowMs = curNow
    let diskState = AppUpdateChecker.loadState()
    if diskState != updateState {
      updateState = diskState
      onMenuBarNeedsUpdate?()
    }
    guard AppUpdateChecker.shouldAutoCheck(state: diskState, nowMs: curNow) else { return }
    let ver = appShortVersion
    let task = Task { [ver, transport] () -> UpdateCheckOutcome in
      await AppUpdateChecker.performCheck(currentVersion: ver, manual: false, transport: transport)
    }
    inFlightUpdateTask = task
    Task { @MainActor [weak self] in
      let outcome = await task.value
      guard let self else { return }
      if self.inFlightUpdateTask == task { self.inFlightUpdateTask = nil }
      self.applyUpdateCheckOutcome(outcome)
    }
  }

  func performManualUpdateCheck(
    transport: any UpdateHTTPTransport = URLSessionUpdateTransport.shared
  ) async -> UpdateCheckOutcome? {
    guard !isCheckingUpdate else { return nil }
    isCheckingUpdate = true
    defer { isCheckingUpdate = false }

    if let existing = inFlightUpdateTask {
      let existingOutcome = await existing.value
      if inFlightUpdateTask == existing { inFlightUpdateTask = nil }
      if case .skippedCooldown = existingOutcome {
        // Proceed with an immediate manual check bypassing 24h cooldown
      } else {
        applyUpdateCheckOutcome(existingOutcome)
        return existingOutcome
      }
    }

    let ver = appShortVersion
    let task = Task { [ver, transport] () -> UpdateCheckOutcome in
      await AppUpdateChecker.performCheck(currentVersion: ver, manual: true, transport: transport)
    }
    inFlightUpdateTask = task
    let outcome = await task.value
    if inFlightUpdateTask == task { inFlightUpdateTask = nil }
    applyUpdateCheckOutcome(outcome)
    return outcome
  }
}

// MARK: - Menu Bar Icon, Menu Formatters, AppDelegate & CLI Entry

enum MenuBarIconFactory {
  @MainActor
  static func makeSparkleIcon(tint: NSColor? = nil) -> NSImage {
    let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
      (tint ?? NSColor.labelColor).setFill()
      for (cx, cy, r, c) in [(7.4, 7.6, 6.2, 1.45), (12.8, 12.8, 2.3, 0.55)]
        as [(CGFloat, CGFloat, CGFloat, CGFloat)]
      {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: cx, y: cy + r))
        p.curve(
          to: NSPoint(x: cx + r, y: cy), controlPoint1: NSPoint(x: cx + c, y: cy + c),
          controlPoint2: NSPoint(x: cx + c, y: cy + c))
        p.curve(
          to: NSPoint(x: cx, y: cy - r), controlPoint1: NSPoint(x: cx + c, y: cy - c),
          controlPoint2: NSPoint(x: cx + c, y: cy - c))
        p.curve(
          to: NSPoint(x: cx - r, y: cy), controlPoint1: NSPoint(x: cx - c, y: cy - c),
          controlPoint2: NSPoint(x: cx - c, y: cy - c))
        p.curve(
          to: NSPoint(x: cx, y: cy + r), controlPoint1: NSPoint(x: cx - c, y: cy + c),
          controlPoint2: NSPoint(x: cx - c, y: cy + c))
        p.close()
        p.fill()
      }
      return true
    }
    img.isTemplate = (tint == nil)
    return img
  }

  @MainActor
  static func makePercentTitle(_ numberText: String, suffix: String, color: NSColor?)
    -> NSAttributedString
  {
    let res = NSMutableAttributedString()
    var na: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    ]
    var sa: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 10, weight: .medium), .baselineOffset: 0.3,
    ]
    if let color {
      na[.foregroundColor] = color
      sa[.foregroundColor] = color
    }
    res.append(NSAttributedString(string: " \(numberText)", attributes: na))
    if !suffix.isEmpty { res.append(NSAttributedString(string: suffix, attributes: sa)) }
    return res
  }
}

enum ProfileMenuEntry: Equatable, Sendable {
  case item(dir: String, title: String, isChecked: Bool)
  case separator
}

enum MenuTitleFormatter {
  static let autoRefreshPresets: [(minutes: Int, title: String)] = [
    (5, "5 分钟"), (10, "10 分钟（默认）"), (15, "15 分钟"), (30, "30 分钟"), (0, "仅手动"),
  ]

  static func profileStatusLabel(_ p: ChromeProfileInfo, disambiguateDir: Bool = false) -> String {
    let base =
      (disambiguateDir && p.displayName != p.dir) ? "\(p.displayName) (\(p.dir))" : p.displayName
    return switch p.status {
    case .connected: "\(base)（已连接）"
    case .chromeClosed: "\(base)（未打开）"
    case .extensionMissing: "\(base)（未安装扩展）"
    }
  }

  static func buildProfileMenuEntries(profiles: [ChromeProfileInfo], activeProfileDir: String)
    -> [ProfileMenuEntry]
  {
    var counts: [String: Int] = [:]
    for p in profiles { counts[p.displayName, default: 0] += 1 }
    let ready = profiles.filter { $0.status != .extensionMissing }
    let missing = profiles.filter { $0.status == .extensionMissing }
    var out = ready.map {
      ProfileMenuEntry.item(
        dir: $0.dir,
        title: profileStatusLabel($0, disambiguateDir: (counts[$0.displayName] ?? 0) > 1),
        isChecked: $0.dir == activeProfileDir)
    }
    if !ready.isEmpty && !missing.isEmpty { out.append(.separator) }
    out += missing.map {
      ProfileMenuEntry.item(
        dir: $0.dir,
        title: profileStatusLabel($0, disambiguateDir: (counts[$0.displayName] ?? 0) > 1),
        isChecked: $0.dir == activeProfileDir)
    }
    return out
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
  private var statusItem: NSStatusItem!, popover: NSPopover!
  private let viewModel = UsageViewModel()
  private var isPresentingUpdateAlert = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    if let bid = Bundle.main.bundleIdentifier {
      let pid = ProcessInfo.processInfo.processIdentifier
      if NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains(where: {
        $0.processIdentifier != pid
      }) {
        NSApp.terminate(nil)
        return
      }
    }
    LaunchAtLoginHelper.repairPathIfMoved()
    let mainMenu = NSMenu()
    let editWrap = NSMenuItem()
    let edit = NSMenu(title: "编辑")
    for (t, sel, k) in [
      ("撤销", Selector(("undo:")), "z"), ("剪切", #selector(NSText.cut(_:)), "x"),
      ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"),
      ("全选", #selector(NSText.selectAll(_:)), "a"),
    ] {
      edit.addItem(withTitle: t, action: sel, keyEquivalent: k)
    }
    editWrap.submenu = edit
    mainMenu.addItem(editWrap)
    NSApp.mainMenu = mainMenu

    let hosting = NSHostingController(
      rootView: PopoverContentView(
        viewModel: viewModel,
        onOpenSettingsMenu: { [weak self] in self?.showSettingsMenu(anchorView: $0) },
        onOpenAutoRefreshMenu: { [weak self] in self?.showAutoRefreshMenu(anchorView: $0) },
        onOpenProfileMenu: { [weak self] in self?.showProfileSwitchMenu(anchorView: $0) }
      ))
    hosting.sizingOptions = [.preferredContentSize]
    popover = NSPopover()
    popover.behavior = .transient
    popover.animates = true
    popover.contentViewController = hosting
    popover.delegate = self

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let btn = statusItem.button {
      btn.imagePosition = .imageLeading
      btn.target = self
      btn.action = #selector(handleStatusBarClick(_:))
      btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
    }
    viewModel.onMenuBarNeedsUpdate = { [weak self] in self?.refreshMenuBarAppearance() }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(handleSystemDidWake), name: NSWorkspace.didWakeNotification,
      object: nil)
    refreshMenuBarAppearance()
  }

  @objc private func handleSystemDidWake() {
    viewModel.handleSystemDidWake()
    refreshMenuBarAppearance()
  }

  private func refreshMenuBarAppearance() {
    guard let btn = statusItem.button else { return }
    let snap = viewModel.snapshot
    let cfg = viewModel.config
    let now = viewModel.nowMs
    let tightest = snap.tightestItem(at: now)
    let allExp = !snap.items.isEmpty && snap.items.allSatisfy { $0.isExpired(at: now) }
    let color: NSColor? = {
      guard let tightest, !allExp else { return nil }
      if tightest.remainingPercent <= 15 {
        return NSColor(name: nil) {
          $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedRed: 0.94, green: 0.39, blue: 0.37, alpha: 1)
            : NSColor(calibratedRed: 0.79, green: 0.23, blue: 0.21, alpha: 1)
        }
      }
      if tightest.remainingPercent <= 35 {
        return NSColor(name: nil) {
          $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedRed: 0.94, green: 0.71, blue: 0.33, alpha: 1)
            : NSColor(calibratedRed: 0.76, green: 0.47, blue: 0.06, alpha: 1)
        }
      }
      return nil
    }()
    btn.image = MenuBarIconFactory.makeSparkleIcon(tint: color)
    if cfg.menuBarStyle == "sparkle_percent" {
      btn.attributedTitle =
        allExp
        ? MenuBarIconFactory.makePercentTitle("···", suffix: "", color: nil)
        : (tightest.map {
          MenuBarIconFactory.makePercentTitle(
            "\($0.displayPercent(metricMode: cfg.metricMode))", suffix: "%", color: color)
        } ?? NSAttributedString(string: ""))
    } else {
      btn.attributedTitle = NSAttributedString(string: "")
    }

    btn.alphaValue =
      viewModel.isRefreshing
      ? 0.62
      : ((!viewModel.bridgeConnected && !snap.hasData)
        ? 0.48
        : ((!viewModel.bridgeConnected || allExp) ? 0.68 : (snap.anyExpired(at: now) ? 0.75 : 1.0)))
    btn.toolTip = viewModel.statusBarTooltipText
  }

  @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
    if let ev = NSApp.currentEvent,
      ev.type == .rightMouseDown || ev.modifierFlags.contains(.control)
    {
      if popover.isShown { popover.performClose(nil) }
      showSettingsMenu(anchorView: sender)
    } else if popover.isShown {
      popover.performClose(nil)
    } else {
      openPopoverIfNeeded(triggerAutoRefresh: true)
    }
  }

  private func openPopoverIfNeeded(triggerAutoRefresh: Bool) {
    guard let btn = statusItem.button, !popover.isShown else { return }
    viewModel.startTicking()
    popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    if triggerAutoRefresh {
      viewModel.requestRefreshIfAllowed(manual: false)
      viewModel.triggerSilentUpdateCheckIfNeeded()
    }
  }

  func popoverDidClose(_ notification: Notification) {
    viewModel.showingRulesSheet = false
    viewModel.stopTicking()
    refreshMenuBarAppearance()
  }

  private func item(_ title: String, _ action: Selector?, checked: Bool = false, key: String = "")
    -> NSMenuItem
  {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
    i.target = self
    i.state = checked ? .on : .off
    return i
  }

  private func buildAutoRefreshSubmenu(currentMinutes: Int) -> NSMenu {
    let sub = NSMenu()
    var matched = false
    for p in MenuTitleFormatter.autoRefreshPresets {
      if currentMinutes == p.minutes { matched = true }
      let i = item(
        p.title, #selector(selectAutoRefreshPreset(_:)), checked: currentMinutes == p.minutes)
      i.tag = p.minutes
      sub.addItem(i)
    }
    sub.addItem(.separator())
    sub.addItem(
      item(
        matched ? "自定义…" : "自定义（\(currentMinutes) 分钟）…", #selector(editCustomAutoRefreshMinutes),
        checked: !matched))
    return sub
  }

  private func buildProfileSwitchSubmenu() -> NSMenu {
    let sub = NSMenu()
    let entries = MenuTitleFormatter.buildProfileMenuEntries(
      profiles: viewModel.profiles, activeProfileDir: viewModel.config.activeProfileDir)
    if entries.isEmpty {
      let empty = NSMenuItem(title: "未检测到 Chrome 账号配置", action: nil, keyEquivalent: "")
      empty.isEnabled = false
      sub.addItem(empty)
    } else {
      for e in entries {
        switch e {
        case .separator: sub.addItem(.separator())
        case .item(let dir, let title, let on):
          let i = item(title, #selector(selectChromeProfile(_:)), checked: on)
          i.representedObject = dir
          sub.addItem(i)
        }
      }
    }
    sub.addItem(.separator())
    sub.addItem(item("重命名当前账号…", #selector(renameActiveChromeProfile)))
    sub.addItem(item("添加 Chrome 账号…", #selector(addCustomChromeProfile)))
    return sub
  }

  private func showAutoRefreshMenu(anchorView: NSView) {
    buildAutoRefreshSubmenu(currentMinutes: viewModel.config.autoRefreshMinutes).popUp(
      positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
  }
  private func showProfileSwitchMenu(anchorView: NSView) {
    viewModel.reloadFromDisk()
    buildProfileSwitchSubmenu().popUp(
      positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
  }

  private func showSettingsMenu(anchorView: NSView) {
    viewModel.reloadFromDisk()
    let menu = NSMenu()
    let cfg = viewModel.config
    if let newVer = viewModel.visibleUpdateVersion {
      menu.addItem(item("发现新版本 v\(newVer) · 前往更新", #selector(openDetectedUpdateReleasePage)))
      menu.addItem(.separator())
    }
    menu.addItem(
      item(
        "菜单栏显示百分比", #selector(toggleMenuBarPercent), checked: cfg.menuBarStyle == "sparkle_percent")
    )
    let metric = NSMenuItem(title: "额度显示口径", action: nil, keyEquivalent: "")
    let mSub = NSMenu()
    mSub.addItem(
      item("显示剩余额度", #selector(selectMetricRemaining), checked: cfg.metricMode != "used"))
    mSub.addItem(item("显示已用额度", #selector(selectMetricUsed), checked: cfg.metricMode == "used"))
    metric.submenu = mSub
    menu.addItem(metric)

    let auto = NSMenuItem(title: "开窗自动刷新", action: nil, keyEquivalent: "")
    auto.submenu = buildAutoRefreshSubmenu(currentMinutes: cfg.autoRefreshMinutes)
    menu.addItem(auto)
    menu.addItem(item("同步规则与说明", #selector(openSyncRulesSheet)))
    menu.addItem(.separator())
    let prof = NSMenuItem(title: "切换 Chrome 账号", action: nil, keyEquivalent: "")
    prof.submenu = buildProfileSwitchSubmenu()
    menu.addItem(prof)
    menu.addItem(item("在 Chrome 打开用量页", #selector(openUsagePageInChrome)))
    menu.addItem(.separator())
    if !LaunchAtLoginHelper.isInStandardApplicationsFolder {
      menu.addItem(item("移入「应用程序」并开启自启", #selector(installAndEnableLogin)))
    } else {
      menu.addItem(
        item("开机自动启动", #selector(toggleLaunchAtLogin), checked: LaunchAtLoginHelper.isEnabled))
    }
    menu.addItem(item("打开扩展目录", #selector(openExtensionFolder)))
    let updateBusy = viewModel.isCheckingUpdate || isPresentingUpdateAlert
    let checkUpdateItem = item(
      viewModel.isCheckingUpdate ? "正在检查更新…" : "检查更新…",
      updateBusy ? nil : #selector(checkForUpdatesManually))
    if updateBusy { checkUpdateItem.isEnabled = false }
    menu.addItem(checkUpdateItem)
    menu.addItem(.separator())
    menu.addItem(item("退出", #selector(quitApp), key: "q"))
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
  }

  @objc private func openDetectedUpdateReleasePage() {
    viewModel.openUpdateReleasePage()
  }

  @objc private func checkForUpdatesManually() {
    if popover.isShown { popover.performClose(nil) }
    guard !viewModel.isCheckingUpdate, !isPresentingUpdateAlert else { return }
    Task { @MainActor [weak self] in
      guard let self, let outcome = await self.viewModel.performManualUpdateCheck() else { return }
      self.presentManualUpdateAlert(for: outcome)
    }
  }

  private func presentManualUpdateAlert(for outcome: UpdateCheckOutcome) {
    guard !isPresentingUpdateAlert else { return }
    isPresentingUpdateAlert = true
    defer { isPresentingUpdateAlert = false }

    let resolvedOutcome: UpdateCheckOutcome
    if case .skippedCooldown(let st) = outcome {
      if st.checkedAtMs > 0 {
        resolvedOutcome = AppUpdateChecker.evaluateOutcome(
          state: st, currentVersion: viewModel.appShortVersion)
      } else {
        resolvedOutcome = .failed(
          kind: .httpError,
          message: "尚未完成远程版本核验，请稍后重试，或直接打开 Releases 页面查看最新版本。",
          state: st)
      }
    } else {
      resolvedOutcome = outcome
    }

    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    switch resolvedOutcome {
    case .updateAvailable(let latestVersion, _, let releaseURL, let summary, _):
      a.alertStyle = .informational
      a.messageText = "发现新版本 v\(latestVersion)"
      var info = "当前版本：v\(viewModel.appShortVersion)\n最新版本：v\(latestVersion)"
      if let summary, !summary.isEmpty {
        info += "\n更新说明：\(summary)"
      }
      info += "\n\n前往 GitHub 下载并执行构建更新后，请在 Chrome 扩展管理页点击 ↻ 刷新扩展。"
      a.informativeText = info
      a.addButton(withTitle: "前往更新")
      a.addButton(withTitle: "稍后")
      if a.runModal() == .alertFirstButtonReturn {
        viewModel.openUpdateReleasePage(url: releaseURL)
      }

    case .upToDate(let currentVersion, _):
      a.alertStyle = .informational
      a.messageText = "当前已是最新版本（v\(currentVersion)）"
      a.informativeText = "你正在使用最新正式版 Gemini 用量菜单栏。"
      a.addButton(withTitle: "好")
      a.runModal()

    case .failed(_, let message, _):
      a.alertStyle = .warning
      a.messageText = "检查更新未完成"
      a.informativeText = message
      a.addButton(withTitle: "打开 Releases 页")
      a.addButton(withTitle: "关闭")
      if a.runModal() == .alertFirstButtonReturn {
        viewModel.openUpdateReleasePage(url: AppUpdateChecker.releasesPageURL)
      }

    case .skippedCooldown:
      a.alertStyle = .warning
      a.messageText = "检查更新未完成"
      a.informativeText = "尚未完成远程版本核验，请稍后重试，或直接打开 Releases 页面查看最新版本。"
      a.addButton(withTitle: "打开 Releases 页")
      a.addButton(withTitle: "关闭")
      if a.runModal() == .alertFirstButtonReturn {
        viewModel.openUpdateReleasePage(url: AppUpdateChecker.releasesPageURL)
      }
    }
  }

  @objc private func openSyncRulesSheet() {
    openPopoverIfNeeded(triggerAutoRefresh: false)
    viewModel.showingRulesSheet = true
  }
  @objc private func toggleMenuBarPercent() { viewModel.toggleMenuBarStyle() }
  @objc private func selectMetricRemaining() {
    if viewModel.config.metricMode != "remaining" { viewModel.toggleMetricMode() }
  }
  @objc private func selectMetricUsed() {
    if viewModel.config.metricMode != "used" { viewModel.toggleMetricMode() }
  }
  @objc private func selectAutoRefreshPreset(_ s: NSMenuItem) {
    viewModel.setAutoRefreshMinutes(s.tag)
  }
  @objc private func selectChromeProfile(_ s: NSMenuItem) {
    if let d = s.representedObject as? String { viewModel.selectProfile(d) }
  }
  @objc private func openUsagePageInChrome() { viewModel.openActiveProfileUsageInChrome() }
  @objc private func openExtensionFolder() { viewModel.openExtensionFolder() }
  @objc private func toggleLaunchAtLogin() {
    try? LaunchAtLoginHelper.setEnabled(!LaunchAtLoginHelper.isEnabled)
  }
  @objc private func quitApp() { NSApp.terminate(nil) }

  @objc private func renameActiveChromeProfile() {
    if popover.isShown { popover.performClose(nil) }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "重命名当前账号（\(viewModel.config.activeProfileDir)）"
    a.informativeText = "输入更易辨认的显示名称（留空可恢复 Chrome 自动识别名称）："
    a.addButton(withTitle: "保存")
    a.addButton(withTitle: "恢复默认")
    a.addButton(withTitle: "取消")
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    f.stringValue = viewModel.activeProfileDisplayName
    f.placeholderString = "例如：主号 / 工作账号"
    a.accessoryView = f
    a.window.initialFirstResponder = f
    let r = a.runModal()
    if r == .alertFirstButtonReturn {
      viewModel.renameActiveProfile(displayName: f.stringValue)
    } else if r == .alertSecondButtonReturn {
      viewModel.renameActiveProfile(displayName: "")
    }
  }

  @objc private func addCustomChromeProfile() {
    if popover.isShown { popover.performClose(nil) }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "添加 Chrome 账号配置"
    a.informativeText = "在目标 Chrome 窗口访问 chrome://version 可查看「个人资料路径」末尾目录名（如 Default、Profile 2）："
    a.addButton(withTitle: "添加")
    a.addButton(withTitle: "取消")
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
    let df = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
    df.placeholderString = "配置目录名（例如 Profile 2）"
    let nf = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    nf.placeholderString = "显示名称（选填，例如 工作账号）"
    box.addSubview(df)
    box.addSubview(nf)
    a.accessoryView = box
    a.window.initialFirstResponder = df
    if a.runModal() == .alertFirstButtonReturn {
      let d = df.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      let n = nf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      if BridgePaths.safeProfileKey(d) != nil {
        viewModel.addCustomProfile(dir: d, displayName: n.isEmpty ? d : n)
      } else {
        warn("配置目录名格式不正确", "请输入合法的 Chrome 配置目录名（如 Default 或 Profile 2，不可包含路径斜杠）。")
      }
    }
  }

  @objc private func editCustomAutoRefreshMinutes() {
    if popover.isShown { popover.performClose(nil) }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "自定义开窗自动刷新间隔"
    a.informativeText = "请输入 1 ~ 1440 之间的整数分钟（仅在你点开卡片且距上次已满该分钟数时才刷新，关窗期间零后台轮询）："
    a.addButton(withTitle: "保存")
    a.addButton(withTitle: "恢复默认")
    a.addButton(withTitle: "取消")
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    f.stringValue =
      viewModel.config.autoRefreshMinutes > 0 ? "\(viewModel.config.autoRefreshMinutes)" : "10"
    f.placeholderString = "1 ~ 1440"
    a.accessoryView = f
    a.window.initialFirstResponder = f
    let r = a.runModal()
    if r == .alertFirstButtonReturn {
      if let m = Int(f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
        (1...1440).contains(m)
      {
        viewModel.setAutoRefreshMinutes(m)
      } else {
        warn("分钟数格式不正确", "请输入 1 到 1440 之间的整数分钟（例如 10 或 45）。")
      }
    } else if r == .alertSecondButtonReturn {
      viewModel.setAutoRefreshMinutes(SharedConfig.default.autoRefreshMinutes)
    }
  }

  @objc private func installAndEnableLogin() {
    if popover.isShown { popover.performClose(nil) }
    do {
      let dst = try LaunchAtLoginHelper.installToApplicationsAndEnableLogin()
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/sh")
      p.arguments = ["-c", "sleep 0.5 && exec /usr/bin/open -g \"$1\"", "_", dst.path]
      try p.run()
      NSApp.terminate(nil)
    } catch {
      NSApp.activate(ignoringOtherApps: true)
      warn("安装到「应用程序」失败", error.localizedDescription)
    }
  }

  private func warn(_ title: String, _ msg: String) {
    let e = NSAlert()
    e.alertStyle = .warning
    e.messageText = title
    e.informativeText = msg
    e.addButton(withTitle: "好")
    e.runModal()
  }
}

enum AppEntryPoint {
  @MainActor private static var retainedDelegate: AppDelegate?

  static func main() {
    Darwin.signal(SIGPIPE, SIG_IGN)
    _ = Darwin.umask(0o077)
    let args = Array(CommandLine.arguments.dropFirst())
    if args.contains("--native-host")
      || args.contains(where: { $0.hasPrefix("chrome-extension://") })
    {
      NativeHost.run()
    }
    if args.contains("--sync-profiles-cache") {
      if let live = ChromeProfileScanner.scanLiveLocalState(), !live.profiles.isEmpty,
        ChromeProfileScanner.writeProfilesCache(live.profiles)
      {
        print("Synced Chrome profiles cache: \(live.profiles.count) profile(s)")
      }
      Darwin.exit(0)
    }
    if let idx = args.firstIndex(of: "--probe-host"), idx + 1 < args.count {
      Darwin.exit(NativeHost.probeHost(executablePath: args[idx + 1]) ? 0 : 1)
    }
    #if DEV_TOOLS
      if args.contains("--self-test") {
        MainActor.assumeIsolated { runSwiftSelfTests() }
        Darwin.exit(0)
      }
      if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count {
        let out = args[idx + 1]
        MainActor.assumeIsolated {
          NSApplication.shared.setActivationPolicy(.prohibited)
          do {
            try OffscreenPreviewRenderer.renderAll(to: out)
            Darwin.exit(0)
          } catch {
            fputs("RENDER_PREVIEW_ERROR: \(error)\n", stderr)
            Darwin.exit(1)
          }
        }
      }
    #endif
    MainActor.assumeIsolated {
      let app = NSApplication.shared
      let d = AppDelegate()
      retainedDelegate = d
      app.delegate = d
      app.setActivationPolicy(.accessory)
      app.run()
    }
  }
}
