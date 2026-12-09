import Darwin
import Foundation

// MARK: - Pure-Swift Chrome Native Messaging Host & AF_UNIX Bridge (v5.0.0 · Zero AppKit · Zero Node.js)

enum NativeHost {
  static let schemaVersion = 5
  static let heartbeatMs = 20_000
  static let staleHostTTLMs: Double = 60_000
  static let errorBackoffMs: Double = 180_000
  static let inFlightTimeoutMs = 18_000
  static let maxFrameBytes: UInt32 = 4 * 1024 * 1024
  static let backoffErrorCodes: Set<String> = ["upstream_error", "rate_limited"]
  static let quotaAllowlistRE =
    #"(当前用量|每周用量|每周限额|额度|用量|上限|剩余|已用|已使用|重置|usage|limit|quota|remaining|reset)"#

  static func run() -> Never {
    Darwin.umask(0o077)
    Darwin.signal(SIGPIPE, SIG_IGN)
    Darwin.signal(SIGTERM, SIG_IGN)
    Darwin.signal(SIGINT, SIG_IGN)
    MainActor.assumeIsolated { NativeHostEngine.shared.start() }
    dispatchMain()
  }

  /// Clean `env -i HOME=...` Native Messaging 4-byte framing handshake self-test (ZERO Node.js).
  static func probeHost(executablePath: String, extraEnv: [String: String] = [:]) -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    var args = ["-i", "HOME=\(BridgePaths.resolvedHomeDir.path)"]
    for (k, v) in extraEnv { args.append("\(k)=\(v)") }
    args.append(contentsOf: [
      executablePath, "chrome-extension://\(ChromeProfileScanner.extensionID)/",
    ])
    proc.arguments = args

    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do { try proc.run() } catch {
      fputs("Probe spawn failed: \(error)\n", stderr)
      return false
    }

    let body = Array(#"{"type":"ping","reqId":1}"#.utf8)
    var lenLE = UInt32(body.count).littleEndian
    var frame = Data()
    withUnsafeBytes(of: &lenLE) { frame.append(contentsOf: $0) }
    frame.append(contentsOf: body)
    try? inPipe.fileHandleForWriting.write(contentsOf: frame)
    try? inPipe.fileHandleForWriting.close()

    let deadline = Date().addingTimeInterval(5.0)
    while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    if proc.isRunning {
      proc.terminate()
      fputs("Probe timed out\n", stderr)
      return false
    }

    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    var offset = 0
    var pong: [String: Any]?
    while offset + 4 <= out.count {
      let fLen = Int(
        out.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
          $0.loadUnaligned(as: UInt32.self).littleEndian
        })
      guard offset + 4 + fLen <= out.count else { break }
      let slice = out.subdata(in: (offset + 4)..<(offset + 4 + fLen))
      offset += 4 + fLen
      if let obj = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any],
        (obj["type"] as? String) == "pong"
      {
        pong = obj
        break
      }
    }
    guard let pong, (pong["schemaVersion"] as? Int) == schemaVersion else {
      let err =
        String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
      fputs(
        "Probe failed (rc=\(proc.terminationStatus), err=\(err.trimmingCharacters(in: .whitespacesAndNewlines)))\n",
        stderr)
      return false
    }
    print(
      "Native Messaging env -i self-test: OK (v\(schemaVersion) pong from pid=\(pong["pid"] ?? 0), profile=\((pong["boundProfileDir"] as? String) ?? "unbound"))"
    )
    return true
  }
}

// MARK: - Wire Payloads

private struct InboundMsg: Decodable {
  let type: String?, reqId: Int?, profileDir: String?, nonce: String?, url: String?, ok: Bool?,
    source: String?
  let accountPath: String?, planTier: String?, items: [QuotaItem]?, summaryLines: [String]?
  let errorCode: String?, errorText: String?, diag: RawDiag?
  struct RawDiag: Decodable {
    let path: String?, rawBars: Double?, validBars: Double?, textLines: Double?,
      rescueLines: Double?
    let bodyTextLen: Double?, bodyTags: String?, iframeCount: Double?, pctLines: Double?
    let hasCurHeading: Bool?, hasWkHeading: Bool?, hasSpinner: Bool?
  }
}

private struct RefreshLock: Codable {
  let pid: Int32
  let profileDir: String?
  let startedAtMs: Double
  let expiresAtMs: Double
}
private struct SocketReq: Decodable {
  let cmd: String?
  let url: String?
}
private struct SocketReply: Encodable {
  let status: String
  let errorCode: String?
  let retryAfterSec: Int?
  let snapshot: UsageSnapshot?
}
private struct FetchCmd: Encodable {
  let type = "fetch_usage"
  let url: String
  let ts: Int64
}

private struct ProfileResolvedMsg: Encodable {
  let type = "profile_resolved", profileDir: String?
  enum CodingKeys: String, CodingKey { case type, profileDir }
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(type, forKey: .type)
    if let profileDir {
      try c.encode(profileDir, forKey: .profileDir)
    } else {
      try c.encodeNil(forKey: .profileDir)
    }
  }
}

private struct StateEnvelope: Encodable {
  let type: String?
  let status: String?
  let connected: Bool?
  let ts: Int64?
  let pid: Int32
  let schemaVersion: Int
  let boundProfileDir: String?
  let boundDisplayName: String?
  let availableProfiles: [CachedChromeProfile]
  let snapshot: UsageSnapshot
  let config: SharedConfig
  let inFlight: Bool
  let reqId: Int?
  let conflictError: String?

  enum CodingKeys: String, CodingKey {
    case type, status, connected, ts, pid, schemaVersion, boundProfileDir, boundDisplayName,
      availableProfiles, snapshot, config, inFlight, reqId, conflictError
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(type, forKey: .type)
    try c.encodeIfPresent(status, forKey: .status)
    try c.encodeIfPresent(connected, forKey: .connected)
    try c.encodeIfPresent(ts, forKey: .ts)
    try c.encode(pid, forKey: .pid)
    try c.encode(schemaVersion, forKey: .schemaVersion)
    if let boundProfileDir {
      try c.encode(boundProfileDir, forKey: .boundProfileDir)
    } else {
      try c.encodeNil(forKey: .boundProfileDir)
    }
    if let boundDisplayName {
      try c.encode(boundDisplayName, forKey: .boundDisplayName)
    } else {
      try c.encodeNil(forKey: .boundDisplayName)
    }
    try c.encode(availableProfiles, forKey: .availableProfiles)
    try c.encode(snapshot, forKey: .snapshot)
    try c.encode(config, forKey: .config)
    try c.encode(inFlight, forKey: .inFlight)
    try c.encodeIfPresent(reqId, forKey: .reqId)
    try c.encodeIfPresent(conflictError, forKey: .conflictError)
  }
}

// MARK: - Single-Threaded Serial Native Host Engine

@MainActor
private final class NativeHostEngine {
  static let shared = NativeHostEngine()

  private let myPid: Int32 = ProcessInfo.processInfo.processIdentifier
  private let socketIOQueue = DispatchQueue(
    label: "com.esmeralda.gemini-usage-host.socket-io", qos: .userInitiated, attributes: .concurrent
  )
  private static let maxSocketClients = 16
  private var activeSocketClients = 0
  private var exiting = false, boundProfileDir: String? = nil, inFlight = false
  private var inFlightWorkItem: DispatchWorkItem?, activeLockURL: URL?
  private var pendingSocketFDs: [Int32] = [], listenFD: Int32 = -1
  private var acceptSource: DispatchSourceRead?, heartbeatTimer: DispatchSourceTimer?
  private var sigTermSource: DispatchSourceSignal?, sigIntSource: DispatchSourceSignal?

  private var hostInfoURL: URL { BridgePaths.hostsDir.appendingPathComponent("host-\(myPid).json") }
  private var socketURL: URL { BridgePaths.stateDir.appendingPathComponent("bridge-\(myPid).sock") }
  private func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

  func start() {
    BridgePaths.ensureSecureStateDirs()
    rotateBootLogIfNeeded()
    pruneDeadHosts()

    // Placeholder host-<pid>.json (profileDir: null) BEFORE auto-bind eliminates cold-start race
    writeHostState(connected: true)
    startSocketServerOrExit()

    let profiles = discoverProfiles()
    _ = loadConfig(profiles: profiles)
    _ = tryAutoBindSingleProfile(profiles: profiles, notifyResolved: false)
    writeHostState(connected: true)

    installSignalAndHeartbeatSources()
    startStdinReaderThread()
    logLine("v5.0.0 host ready on \(socketURL.path)")
  }

  private func rotateBootLogIfNeeded() {
    let path = BridgePaths.bootLogURL.path
    guard
      let sz = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?
        .intValue, sz > 512 * 1024,
      let txt = try? String(contentsOfFile: path, encoding: .utf8)
    else { return }
    let tail = txt.split(separator: "\n", omittingEmptySubsequences: false).suffix(200).joined(
      separator: "\n")
    if let d = (tail.hasSuffix("\n") ? tail : tail + "\n").data(using: .utf8) {
      BridgePaths.writeSecureFileAtomic(data: d, to: BridgePaths.bootLogURL)
    }
  }

  private func logLine(_ msg: String) {
    guard
      let d = "[\(ISO8601DateFormatter().string(from: Date()))] pid=\(myPid) \(msg)\n".data(
        using: .utf8)
    else { return }
    let fd = Darwin.open(BridgePaths.bootLogURL.path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    _ = d.withUnsafeBytes { $0.baseAddress.map { Darwin.write(fd, $0, d.count) } }
    Darwin.close(fd)
  }

  private func installSignalAndHeartbeatSources() {
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.cleanupAndExit(0) } }
    term.resume()
    sigTermSource = term
    let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    intr.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.cleanupAndExit(0) } }
    intr.resume()
    sigIntSource = intr

    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(
      deadline: .now() + .milliseconds(NativeHost.heartbeatMs),
      repeating: .milliseconds(NativeHost.heartbeatMs))
    t.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.exiting else { return }
        if Darwin.getppid() == 1 {
          self.logLine("ppid=1, exiting")
          self.cleanupAndExit(0)
        }
        self.pruneDeadHosts()
        self.writeHostState(connected: true)
      }
    }
    t.resume()
    heartbeatTimer = t
  }

  private func startStdinReaderThread() {
    Thread.detachNewThread {
      func readExact(_ count: Int) -> Data? {
        var buf = Data(count: count)
        var off = 0
        while off < count {
          let n = buf.withUnsafeMutableBytes {
            $0.baseAddress.map { Darwin.read(STDIN_FILENO, $0.advanced(by: off), count - off) }
              ?? -1
          }
          if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { return nil }
        }
        return buf
      }
      while let hdr = readExact(4) {
        let len = hdr.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        if len > NativeHost.maxFrameBytes {
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              NativeHostEngine.shared.logLine("frame too large: \(len)")
              NativeHostEngine.shared.cleanupAndExit(1)
            }
          }
          return
        }
        if len == 0 { continue }
        guard let body = readExact(Int(len)) else { break }
        DispatchQueue.main.async {
          MainActor.assumeIsolated { NativeHostEngine.shared.handleStdinFrame(body) }
        }
      }
      DispatchQueue.main.async {
        MainActor.assumeIsolated { NativeHostEngine.shared.cleanupAndExit(0) }
      }
    }
  }

  private func startSocketServerOrExit() {
    let sockPath = socketURL.standardizedFileURL.path
    try? FileManager.default.removeItem(atPath: sockPath)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      logLine("socket failed errno=\(errno)")
      cleanupAndExit(1)
    }
    _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
    let fl = Darwin.fcntl(fd, F_GETFL, 0)
    if fl >= 0 { _ = Darwin.fcntl(fd, F_SETFL, fl | O_NONBLOCK) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = sockPath.utf8CString
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count <= maxLen else {
      Darwin.close(fd)
      logLine("socket path too long")
      cleanupAndExit(1)
    }
    withUnsafeMutablePointer(to: &addr.sun_path) {
      $0.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
        for i in 0..<bytes.count { dst[i] = bytes[i] }
      }
    }

    let bindRC = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bindRC == 0, Darwin.listen(fd, 16) == 0 else {
      let err = errno
      Darwin.close(fd)
      logLine("socket bind/listen failed errno=\(err)")
      let hasTestChromeEnv =
        !(ProcessInfo.processInfo.environment["GEMINI_USAGE_CHROME_DIR"]?.isEmpty ?? true)
      if err == EPERM && hasTestChromeEnv { return }
      cleanupAndExit(1)
    }
    _ = Darwin.chmod(sockPath, 0o600)
    listenFD = fd
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptClients() } }
    src.resume()
    acceptSource = src
  }

  private func acceptClients() {
    guard listenFD >= 0, !exiting else { return }
    while true {
      var addr = sockaddr_un()
      var len = socklen_t(MemoryLayout<sockaddr_un>.size)
      let cfd = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &len) }
      }
      if cfd < 0 { break }
      if activeSocketClients >= Self.maxSocketClients {
        Darwin.close(cfd)
        continue
      }
      activeSocketClients += 1
      _ = Darwin.fcntl(cfd, F_SETFD, FD_CLOEXEC)
      let fl = Darwin.fcntl(cfd, F_GETFL, 0)
      if fl >= 0 { _ = Darwin.fcntl(cfd, F_SETFL, fl & ~O_NONBLOCK) }
      var one: Int32 = 1
      var tv = timeval(tv_sec: 3, tv_usec: 0)
      setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

      socketIOQueue.async {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while raw.count <= 64 * 1024 {
          let n = Darwin.recv(cfd, &buf, buf.count, 0)
          if n > 0 {
            raw.append(contentsOf: buf[0..<n])
            if let nl = raw.firstIndex(of: UInt8(ascii: "\n")) {
              let slice = raw.subdata(in: 0..<nl)
              DispatchQueue.main.async {
                MainActor.assumeIsolated { NativeHostEngine.shared.handleSocketCmd(slice, fd: cfd) }
              }
              return
            }
          } else if n < 0 && errno == EINTR {
            continue
          } else {
            break
          }
        }
        Darwin.close(cfd)
        DispatchQueue.main.async {
          MainActor.assumeIsolated { NativeHostEngine.shared.releaseSocketClientSlot() }
        }
      }
    }
  }

  private func releaseSocketClientSlot() {
    if activeSocketClients > 0 { activeSocketClients -= 1 }
  }

  nonisolated private static func writeSocketLineSync(_ data: Data, to fd: Int32) {
    var line = data
    line.append(UInt8(ascii: "\n"))
    var sent = 0
    while sent < line.count {
      let n = line.withUnsafeBytes {
        $0.baseAddress.map { Darwin.send(fd, $0.advanced(by: sent), line.count - sent, 0) } ?? -1
      }
      if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { break }
    }
    Darwin.close(fd)
  }

  private func writeSocketLineAsync(_ data: Data, to fd: Int32) {
    socketIOQueue.async {
      Self.writeSocketLineSync(data, to: fd)
      DispatchQueue.main.async {
        MainActor.assumeIsolated { NativeHostEngine.shared.releaseSocketClientSlot() }
      }
    }
  }

  private func replySocket<T: Encodable>(_ val: T, fd: Int32) {
    writeSocketLineAsync(
      (try? JSONEncoder().encode(val)) ?? Data(#"{"status":"error"}"#.utf8), to: fd)
  }

  private func flushSockets(_ val: SocketReply, synchronous: Bool = false) {
    let fds = pendingSocketFDs
    pendingSocketFDs.removeAll()
    guard !fds.isEmpty else { return }
    let d = (try? JSONEncoder().encode(val)) ?? Data(#"{"status":"error"}"#.utf8)
    for fd in fds {
      if synchronous {
        Self.writeSocketLineSync(d, to: fd)
        releaseSocketClientSlot()
      } else {
        writeSocketLineAsync(d, to: fd)
      }
    }
  }

  private func handleSocketCmd(_ lineData: Data, fd: Int32) {
    guard !exiting else {
      Darwin.close(fd)
      releaseSocketClientSlot()
      return
    }
    guard let req = try? JSONDecoder().decode(SocketReq.self, from: lineData) else {
      writeSocketLineAsync(Data(#"{"status":"bad_request"}"#.utf8), to: fd)
      return
    }
    switch req.cmd {
    case "status":
      let p = discoverProfiles()
      let displayName = boundProfileDir.flatMap { d in p.first(where: { $0.dir == d })?.displayName
      }
      replySocket(
        StateEnvelope(
          type: nil, status: "ok", connected: true, ts: nil, pid: myPid, schemaVersion: 5,
          boundProfileDir: boundProfileDir, boundDisplayName: displayName,
          availableProfiles: p, snapshot: loadSnapshot(for: boundProfileDir, profiles: p),
          config: loadConfig(profiles: p), inFlight: inFlight, reqId: nil, conflictError: nil
        ),
        fd: fd
      )
    case "refresh":
      triggerRefresh(requestedURL: req.url, socketFD: fd)
    default:
      writeSocketLineAsync(Data(#"{"status":"unknown_cmd"}"#.utf8), to: fd)
    }
  }

  // MARK: - Profile Discovery, Binding, Refresh Lock & Snapshot Persistence

  private func cleanDir(_ raw: String?) -> String? {
    guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
      BridgePaths.safeProfileKey(t) != nil
    else { return nil }
    return t
  }

  private func discoverProfiles() -> [CachedChromeProfile] {
    let hasTestEnv =
      !(ProcessInfo.processInfo.environment["GEMINI_USAGE_CHROME_DIR"]?.isEmpty ?? true)
    var base: [CachedChromeProfile] = []
    var ephemeral = Set<String>()
    if let live = ChromeProfileScanner.scanLiveLocalState() {
      base = live.profiles
      ephemeral = live.ephemeralDirs
      if !base.isEmpty && !hasTestEnv { ChromeProfileScanner.writeProfilesCache(base) }
    } else {
      base = ChromeProfileScanner.readProfilesCache()
    }
    var map = Dictionary(uniqueKeysWithValues: base.map { ($0.dir, $0) })
    if let cfg = BridgePaths.readJSON(SharedConfig.self, from: BridgePaths.configURL) {
      for c in cfg.customProfiles where !ephemeral.contains(c.dir) {
        if let ex = map[c.dir] {
          map[c.dir] = CachedChromeProfile(
            dir: ex.dir, displayName: c.displayName != c.dir ? c.displayName : ex.displayName,
            extensionInstalled: ex.extensionInstalled)
        } else {
          map[c.dir] = CachedChromeProfile(
            dir: c.dir, displayName: c.displayName, extensionInstalled: false)
        }
      }
    }
    return map.values.sorted { (a, b) in
      (a.dir == "Default") != (b.dir == "Default")
        ? (a.dir == "Default") : (a.dir.localizedStandardCompare(b.dir) == .orderedAscending)
    }
  }

  private func loadConfig(profiles: [CachedChromeProfile]) -> SharedConfig {
    let inst = profiles.filter(\.extensionInstalled)
    let fb = inst.count == 1 ? inst[0].dir : (profiles.count == 1 ? profiles[0].dir : "Default")
    return SharedConfigStore.shared.load(fallbackProfileDir: fb, createIfMissing: true)
  }

  private func loadSnapshot(for dir: String?, profiles: [CachedChromeProfile]) -> UsageSnapshot {
    guard let d = cleanDir(dir) else { return .empty }
    let url = BridgePaths.snapshotURL(
      for: d, installedProfileDirs: profiles.filter(\.extensionInstalled).map(\.dir))
    return BridgePaths.readJSON(UsageSnapshot.self, from: url)?.sanitized(nowMs: nowMs()) ?? .empty
  }

  private func saveBoundSnapshot(_ snap: UsageSnapshot) {
    guard let d = boundProfileDir, let key = BridgePaths.safeProfileKey(d) else { return }
    BridgePaths.writeJSON(
      snap.sanitized(nowMs: nowMs()),
      to: BridgePaths.snapshotsDir.appendingPathComponent("\(key).json"))
  }

  private func writeHostState(connected: Bool) {
    guard !exiting else { return }
    BridgePaths.writeJSON(
      HostRecord(
        connected: connected, pid: myPid, profileDir: boundProfileDir,
        socketPath: socketURL.standardizedFileURL.path, updatedAtMs: nowMs()), to: hostInfoURL)
  }

  private func pruneDeadHosts() {
    let fm = FileManager.default
    let ts = nowMs()
    let prefix = BridgePaths.stateDir.standardizedFileURL.path + "/"
    for name in (try? fm.contentsOfDirectory(atPath: BridgePaths.hostsDir.path)) ?? []
    where name.hasPrefix("host-") && name.hasSuffix(".json") {
      let url = BridgePaths.hostsDir.appendingPathComponent(name)
      guard let rec = BridgePaths.readJSON(HostRecord.self, from: url) else {
        try? fm.removeItem(at: url)
        continue
      }
      if rec.pid != myPid
        && (!BridgePaths.isProcessAlive(rec.pid) || rec.updatedAtMs <= 0
          || (ts - rec.updatedAtMs) > NativeHost.staleHostTTLMs)
      {
        try? fm.removeItem(at: url)
        if rec.socketPath.hasPrefix(prefix) { try? fm.removeItem(atPath: rec.socketPath) }
      }
    }
    for name in (try? fm.contentsOfDirectory(atPath: BridgePaths.stateDir.path)) ?? [] {
      if name.hasPrefix("bridge-") && name.hasSuffix(".sock"),
        let pid = Int32(name.dropFirst(7).dropLast(5)), pid != myPid,
        !BridgePaths.isProcessAlive(pid)
      {
        try? fm.removeItem(at: BridgePaths.stateDir.appendingPathComponent(name))
      } else if name == "refresh.lock" || (name.hasPrefix("refresh-") && name.hasSuffix(".lock")) {
        let u = BridgePaths.stateDir.appendingPathComponent(name)
        if let lk = BridgePaths.readJSON(RefreshLock.self, from: u) {
          if lk.expiresAtMs > ts && BridgePaths.isProcessAlive(lk.pid) { continue }
        } else if let mtime =
          (try? fm.attributesOfItem(atPath: u.path)[.modificationDate] as? Date)?
          .timeIntervalSince1970, (ts - mtime * 1000.0) < 2_000
        {
          continue
        }
        try? fm.removeItem(at: u)
      }
    }
    if let pb = BridgePaths.readJSON(PendingBindPayload.self, from: BridgePaths.pendingBindURL),
      Double(pb.expiresAtMs) < ts
    {
      try? fm.removeItem(at: BridgePaths.pendingBindURL)
    }
  }

  private func sendToExtension<T: Encodable>(_ val: T) {
    guard !exiting, let body = try? JSONEncoder().encode(val),
      body.count <= Int(NativeHost.maxFrameBytes)
    else { return }
    var lenLE = UInt32(body.count).littleEndian
    var frame = Data(capacity: 4 + body.count)
    withUnsafeBytes(of: &lenLE) { frame.append(contentsOf: $0) }
    frame.append(body)
    var written = 0
    while written < frame.count {
      let n = frame.withUnsafeBytes {
        $0.baseAddress.map {
          Darwin.write(STDOUT_FILENO, $0.advanced(by: written), frame.count - written)
        } ?? -1
      }
      if n > 0 {
        written += n
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        logLine("stdout write failed errno=\(errno), exiting")
        cleanupAndExit(0)
      }
    }
  }

  private func sendState(type: String, reqId: Int? = nil, conflictError: String? = nil) {
    let p = discoverProfiles()
    let displayName = boundProfileDir.flatMap { d in p.first(where: { $0.dir == d })?.displayName }
    sendToExtension(
      StateEnvelope(
        type: type, status: nil, connected: nil, ts: Int64(nowMs()), pid: myPid, schemaVersion: 5,
        boundProfileDir: boundProfileDir, boundDisplayName: displayName,
        availableProfiles: p, snapshot: loadSnapshot(for: boundProfileDir, profiles: p),
        config: loadConfig(profiles: p), inFlight: inFlight, reqId: reqId,
        conflictError: conflictError
      )
    )
  }

  private func otherLiveHosts() -> (count: Int, claimed: Set<String>) {
    let ts = nowMs()
    var claimed = Set<String>()
    var count = 0
    for name in (try? FileManager.default.contentsOfDirectory(atPath: BridgePaths.hostsDir.path))
      ?? [] where name.hasPrefix("host-") && name.hasSuffix(".json")
    {
      guard
        let rec = BridgePaths.readJSON(
          HostRecord.self, from: BridgePaths.hostsDir.appendingPathComponent(name)),
        rec.pid != myPid, rec.updatedAtMs > 0, (ts - rec.updatedAtMs) <= NativeHost.staleHostTTLMs,
        BridgePaths.isProcessAlive(rec.pid)
      else { continue }
      count += 1
      if let d = cleanDir(rec.profileDir) { claimed.insert(d) }
    }
    return (count, claimed)
  }

  private func isAcceptable(_ dir: String, profiles: [CachedChromeProfile]) -> Bool {
    cleanDir(dir) != nil
      && (dir == "Default" || profiles.isEmpty || profiles.contains { $0.dir == dir })
  }

  private func markInstalledInCache(_ dir: String, profiles: [CachedChromeProfile]) {
    guard let d = cleanDir(dir) else { return }
    var list = ChromeProfileScanner.readProfilesCache()
    if list.isEmpty { list = profiles }
    if let idx = list.firstIndex(where: { $0.dir == d }) {
      if list[idx].extensionInstalled { return }
      list[idx] = CachedChromeProfile(
        dir: d, displayName: list[idx].displayName, extensionInstalled: true)
    } else {
      list.append(
        CachedChromeProfile(
          dir: d, displayName: profiles.first(where: { $0.dir == d })?.displayName ?? d,
          extensionInstalled: true))
    }
    ChromeProfileScanner.writeProfilesCache(list)
  }

  @discardableResult
  private func applyBind(_ dir: String, profiles: [CachedChromeProfile], notify: Bool) -> Bool {
    guard let d = cleanDir(dir), isAcceptable(d, profiles: profiles) else { return false }
    boundProfileDir = d
    markInstalledInCache(d, profiles: profiles)
    _ = loadSnapshot(for: d, profiles: profiles)
    writeHostState(connected: true)
    if notify { sendToExtension(ProfileResolvedMsg(profileDir: d)) }
    return true
  }

  @discardableResult
  private func tryAutoBindSingleProfile(profiles: [CachedChromeProfile], notifyResolved: Bool)
    -> Bool
  {
    guard boundProfileDir == nil else { return false }
    let (otherCount, claimed) = otherLiveHosts()
    let inst = profiles.filter(\.extensionInstalled)
    if inst.count == 1 && !claimed.contains(inst[0].dir) && otherCount == 0 {
      return applyBind(inst[0].dir, profiles: profiles, notify: notifyResolved)
    }
    if inst.isEmpty && otherCount == 0 {
      let fb = cleanDir(loadConfig(profiles: profiles).activeProfileDir) ?? "Default"
      if !claimed.contains(fb) { return applyBind(fb, profiles: profiles, notify: notifyResolved) }
    }
    return false
  }

  private func handleClaimBind(_ rawNonce: String?) {
    guard let raw = rawNonce?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      raw.range(of: #"^[0-9a-f]{16,64}$"#, options: .regularExpression) != nil,
      let pb = BridgePaths.readJSON(PendingBindPayload.self, from: BridgePaths.pendingBindURL)
    else { return }
    let now = Int64(nowMs())
    if pb.expiresAtMs < now {
      try? FileManager.default.removeItem(at: BridgePaths.pendingBindURL)
      return
    }
    guard raw == pb.nonce.lowercased(), let target = cleanDir(pb.profileDir) else { return }
    // Anti-hijack guards: never rebind a host already bound to another profile, and never steal a claimed profile
    if let cur = boundProfileDir, cur != target { return }
    if otherLiveHosts().claimed.contains(target) { return }

    let claimTmp =
      BridgePaths.pendingBindURL.path + ".claimed.\(myPid).\(UUID().uuidString.lowercased())"
    guard Darwin.rename(BridgePaths.pendingBindURL.path, claimTmp) == 0 else { return }
    let claimedURL = URL(fileURLWithPath: claimTmp)
    guard let verified = BridgePaths.readJSON(PendingBindPayload.self, from: claimedURL),
      verified.nonce.lowercased() == raw, verified.expiresAtMs >= Int64(nowMs()),
      let verifiedTarget = cleanDir(verified.profileDir), verifiedTarget == target
    else {
      // TOCTOU protection: restore if a newer concurrent pending-bind replaced the file before rename
      if !FileManager.default.fileExists(atPath: BridgePaths.pendingBindURL.path) {
        _ = Darwin.rename(claimTmp, BridgePaths.pendingBindURL.path)
      } else {
        _ = Darwin.unlink(claimTmp)
      }
      return
    }
    _ = Darwin.unlink(claimTmp)
    let profiles = discoverProfiles()
    boundProfileDir = verifiedTarget
    markInstalledInCache(verifiedTarget, profiles: profiles)
    _ = loadSnapshot(for: verifiedTarget, profiles: profiles)
    writeHostState(connected: true)
    sendToExtension(ProfileResolvedMsg(profileDir: verifiedTarget))
  }

  private func acquireLock(ts: Double, dir: String) -> (ok: Bool, retrySec: Int) {
    guard let key = BridgePaths.safeProfileKey(dir) else { return (false, 2) }
    let url = BridgePaths.stateDir.appendingPathComponent("refresh-\(key).lock")
    let data =
      (try? JSONEncoder().encode(
        RefreshLock(
          pid: myPid, profileDir: dir, startedAtMs: ts,
          expiresAtMs: ts + Double(NativeHost.inFlightTimeoutMs)))) ?? Data()
    let tmpPath =
      BridgePaths.stateDir.appendingPathComponent(
        ".refresh-\(key).\(myPid).\(UUID().uuidString.lowercased()).tmp"
      ).path
    let tfd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    guard tfd >= 0 else { return (false, 5) }
    var wrote = 0
    while wrote < data.count {
      let n = data.withUnsafeBytes {
        $0.baseAddress.map { Darwin.write(tfd, $0.advanced(by: wrote), data.count - wrote) } ?? -1
      }
      if n > 0 { wrote += n } else if n < 0 && errno == EINTR { continue } else { break }
    }
    Darwin.close(tfd)
    defer { _ = Darwin.unlink(tmpPath) }
    guard wrote == data.count else { return (false, 5) }

    for _ in 0..<2 {
      // POSIX atomic content-lock: link(2) fails with EEXIST and guarantees full JSON is visible immediately
      if Darwin.link(tmpPath, url.path) == 0 {
        activeLockURL = url
        return (true, 0)
      }
      if errno != EEXIST { return (false, 5) }
      if let cur = BridgePaths.readJSON(RefreshLock.self, from: url) {
        if cur.pid != myPid && cur.expiresAtMs > ts && BridgePaths.isProcessAlive(cur.pid) {
          return (false, max(1, Int(ceil((cur.expiresAtMs - ts) / 1000.0))))
        }
      } else if let mtime =
        (try? FileManager.default.attributesOfItem(atPath: url.path)[
          .modificationDate] as? Date)?.timeIntervalSince1970, (ts - mtime * 1000.0) < 2_000
      {
        return (false, 2)
      }
      _ = Darwin.unlink(url.path)
    }
    return (false, 2)
  }

  private func clearInFlight() {
    inFlight = false
    inFlightWorkItem?.cancel()
    inFlightWorkItem = nil
    let url =
      activeLockURL
      ?? boundProfileDir.flatMap { BridgePaths.safeProfileKey($0) }.map {
        BridgePaths.stateDir.appendingPathComponent("refresh-\($0).lock")
      }
    activeLockURL = nil
    if let url, let cur = BridgePaths.readJSON(RefreshLock.self, from: url), cur.pid == myPid {
      _ = Darwin.unlink(url.path)
    }
  }

  private func triggerRefresh(requestedURL: String?, socketFD: Int32?) {
    if let u = requestedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty,
      u != SharedConfig.canonicalUsageURLString
    {
      if let fd = socketFD {
        replySocket(
          SocketReply(
            status: "invalid_url", errorCode: "invalid_url", retryAfterSec: nil,
            snapshot: loadSnapshot(for: boundProfileDir, profiles: discoverProfiles())), fd: fd)
      } else {
        sendState(type: "state_sync")
      }
      return
    }
    let profiles = discoverProfiles()
    if boundProfileDir == nil {
      _ = tryAutoBindSingleProfile(profiles: profiles, notifyResolved: true)
    }
    guard let bound = boundProfileDir else {
      if let fd = socketFD {
        replySocket(
          SocketReply(
            status: "unbound_profile", errorCode: "unbound_profile", retryAfterSec: nil,
            snapshot: .empty), fd: fd)
      } else {
        sendState(type: "state_sync")
      }
      return
    }
    if inFlight {
      if let fd = socketFD { pendingSocketFDs.append(fd) }
      return
    }

    let ts = nowMs()
    let snap = loadSnapshot(for: bound, profiles: profiles)
    let cooldownMs = Double(loadConfig(profiles: profiles).cooldownSec) * 1000.0
    let lockUntil = max(snap.cooldownUntilMs, snap.backoffUntilMs)
    if lockUntil > ts {
      let reason =
        (snap.backoffUntilMs > snap.cooldownUntilMs && snap.backoffUntilMs > ts)
        ? "backoff" : "cooldown"
      if let fd = socketFD {
        replySocket(
          SocketReply(
            status: reason, errorCode: nil,
            retryAfterSec: max(1, Int(ceil((lockUntil - ts) / 1000.0))), snapshot: snap), fd: fd)
      } else {
        sendState(type: "state_sync")
      }
      return
    }
    let lk = acquireLock(ts: ts, dir: bound)
    guard lk.ok else {
      if let fd = socketFD {
        replySocket(
          SocketReply(
            status: "cooldown", errorCode: nil, retryAfterSec: lk.retrySec, snapshot: snap), fd: fd)
      } else {
        sendState(type: "state_sync")
      }
      return
    }

    inFlight = true
    if let fd = socketFD { pendingSocketFDs.append(fd) }
    saveBoundSnapshot(
      UsageSnapshot(
        status: snap.status, updatedAtMs: snap.updatedAtMs, lastAttemptAtMs: ts,
        cooldownUntilMs: snap.cooldownUntilMs, backoffUntilMs: snap.backoffUntilMs,
        accountPath: snap.accountPath, profileDir: bound, planTier: snap.planTier,
        items: snap.items, summaryLines: snap.summaryLines, errorCode: snap.errorCode,
        errorText: snap.errorText, source: snap.source))

    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.inFlight else { return }
        self.clearInFlight()
        let cur = self.loadSnapshot(for: self.boundProfileDir, profiles: self.discoverProfiles())
        let now = self.nowMs()
        let out = UsageSnapshot(
          status: cur.updatedAtMs > 0 ? "stale_error" : "error", updatedAtMs: cur.updatedAtMs,
          lastAttemptAtMs: now, cooldownUntilMs: now + cooldownMs, backoffUntilMs: 0,
          accountPath: cur.accountPath, profileDir: self.boundProfileDir, planTier: cur.planTier,
          items: cur.items, summaryLines: cur.summaryLines, errorCode: "timeout",
          errorText: "等待浏览器同步超时，请稍后再试", source: cur.source)
        self.saveBoundSnapshot(out)
        self.flushSockets(
          SocketReply(
            status: "timeout", errorCode: "timeout", retryAfterSec: Int(ceil(cooldownMs / 1000.0)),
            snapshot: out))
        self.sendState(type: "state_sync")
      }
    }
    inFlightWorkItem = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(NativeHost.inFlightTimeoutMs), execute: work)
    sendToExtension(FetchCmd(url: SharedConfig.canonicalUsageURLString, ts: Int64(ts)))
  }

  private func handleStdinFrame(_ data: Data) {
    guard !exiting, let msg = try? JSONDecoder().decode(InboundMsg.self, from: data),
      let type = msg.type
    else {
      logLine("invalid stdin json")
      return
    }
    switch type {
    case "hello", "ping":
      let profiles = discoverProfiles()
      let inc = cleanDir(msg.profileDir)
      let (_, claimed) = otherLiveHosts()
      var notify = false
      var conflict = false
      if let d = inc, isAcceptable(d, profiles: profiles), !claimed.contains(d) {
        applyBind(d, profiles: profiles, notify: false)
      } else if let d = inc, claimed.contains(d) {
        boundProfileDir = nil
        conflict = true
      } else if boundProfileDir == nil {
        notify = tryAutoBindSingleProfile(profiles: profiles, notifyResolved: false)
      } else if inc == nil && type == "hello" {
        notify = true
      }
      writeHostState(connected: true)
      sendState(type: "pong", reqId: msg.reqId)
      if conflict {
        sendToExtension(ProfileResolvedMsg(profileDir: nil))
      } else if notify, let b = boundProfileDir {
        sendToExtension(ProfileResolvedMsg(profileDir: b))
      }
      sendState(type: "state_sync", reqId: msg.reqId)

    case "set_profile_binding":
      let profiles = discoverProfiles()
      let (_, claimed) = otherLiveHosts()
      if let d = cleanDir(msg.profileDir), claimed.contains(d) {
        sendState(type: "state_sync", reqId: msg.reqId, conflictError: "该 Chrome 账号已由另一窗口占用，请勿重复绑定")
        return
      }
      if let d = cleanDir(msg.profileDir), isAcceptable(d, profiles: profiles) {
        applyBind(d, profiles: profiles, notify: true)
      }
      sendState(type: "state_sync", reqId: msg.reqId)

    case "claim_bind":
      handleClaimBind(msg.nonce)
      sendState(type: "state_sync")
    case "request_refresh":
      writeHostState(connected: true)
      triggerRefresh(requestedURL: msg.url, socketFD: nil)
    case "usage_result":
      handleUsageResult(msg)
    default: break
    }
  }

  private func handleUsageResult(_ msg: InboundMsg) {
    if msg.errorCode == "busy" { return }
    let isPassive = (msg.source == "passive_tab")
    if isPassive && inFlight { return }

    let profiles = discoverProfiles()
    if boundProfileDir == nil {
      _ = tryAutoBindSingleProfile(profiles: profiles, notifyResolved: true)
    }
    let rawPath = (msg.accountPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let isCanonical = rawPath.isEmpty || rawPath == "/usage" || rawPath == "/u/0/usage"
    if isPassive && !isCanonical { return }

    guard let bound = boundProfileDir else {
      if !isPassive {
        clearInFlight()
        flushSockets(
          SocketReply(
            status: "unbound_profile", errorCode: "unbound_profile", retryAfterSec: nil,
            snapshot: .empty))
      }
      sendState(type: "state_sync")
      return
    }
    if !isPassive { clearInFlight() }

    let prev = loadSnapshot(for: bound, profiles: profiles)
    let cooldownMs = Double(loadConfig(profiles: profiles).cooldownSec) * 1000.0
    let ts = nowMs()
    let items = QuotaItem.normalizeItems(msg.items ?? [], refMs: ts)
    let summary =
      items.isEmpty
      ? Array(
        (msg.summaryLines ?? []).map { String(ChromeProfileScanner.redactEmail($0).prefix(80)) }
          .filter {
            !$0.isEmpty
              && $0.range(
                of: NativeHost.quotaAllowlistRE, options: [.regularExpression, .caseInsensitive])
                != nil
          }.prefix(4)) : []

    if msg.ok == true && isCanonical && (!items.isEmpty || !summary.isEmpty) {
      let t = msg.planTier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let tier =
        (t.range(
          of: #"^(ULTRA|PRO|PLUS|ADVANCED)$"#, options: [.regularExpression, .caseInsensitive])
          != nil) ? t.uppercased() : prev.planTier
      let path =
        (rawPath == "/usage" || rawPath == "/u/0/usage")
        ? rawPath : (prev.accountPath.isEmpty ? "/usage" : prev.accountPath)
      let next = UsageSnapshot(
        status: "ok", updatedAtMs: ts, lastAttemptAtMs: ts, cooldownUntilMs: ts + cooldownMs,
        backoffUntilMs: 0, accountPath: path, profileDir: bound, planTier: tier, items: items,
        summaryLines: summary, errorCode: nil, errorText: nil, source: msg.source ?? "chrome_bridge"
      )
      saveBoundSnapshot(next)
      writeHostState(connected: true)
      if !isPassive {
        flushSockets(SocketReply(status: "ok", errorCode: nil, retryAfterSec: nil, snapshot: next))
      }
      sendState(type: "state_sync")
      return
    }

    if isPassive && prev.updatedAtMs > 0 { return }
    func tok(_ s: String?, _ fb: String) -> String {
      let c = String(
        (s ?? "").lowercased().replacingOccurrences(
          of: #"[^a-z0-9_]"#, with: "", options: .regularExpression
        ).prefix(40))
      return c.isEmpty ? fb : c
    }
    let errCode = tok(!isCanonical ? "non_canonical_account_path" : msg.errorCode, "fetch_failed")
    if let d = msg.diag, errCode == "parse_timeout" || errCode == "spa_loading_timeout" {
      let p = d.path ?? ""
      let sp =
        (p.isEmpty || p.range(of: #"^(?:\/u\/\d+)?\/usage$"#, options: .regularExpression) != nil)
        ? p : "/non_usage"
      let tags = String(
        (d.bodyTags ?? "").lowercased().replacingOccurrences(
          of: #"[^a-z0-9,-]"#, with: "", options: .regularExpression
        ).prefix(120))
      func nn(_ v: Double?) -> Int { (v != nil && v!.isFinite && v! >= 0) ? Int(v!) : 0 }
      logLine(
        "usage_diag errorCode=\(errCode) source=\(tok(msg.source, "chrome_bridge")) path=\(sp) rawBars=\(nn(d.rawBars)) validBars=\(nn(d.validBars)) textLines=\(nn(d.textLines)) rescueLines=\(nn(d.rescueLines)) bodyLen=\(nn(d.bodyTextLen)) tags=\(tags) iframes=\(nn(d.iframeCount)) pctLines=\(nn(d.pctLines)) cur=\(d.hasCurHeading == true) wk=\(d.hasWkHeading == true) spin=\(d.hasSpinner == true)"
      )
    }

    let isBackoff = NativeHost.backoffErrorCodes.contains(errCode)
    let lockMs = isBackoff ? NativeHost.errorBackoffMs : cooldownMs
    let prevItems = QuotaItem.normalizeItems(prev.items, refMs: ts)
    let redErr = ChromeProfileScanner.redactEmail(msg.errorText ?? "本次刷新未成功，稍后可重试")
    let next = UsageSnapshot(
      status: prev.updatedAtMs > 0 ? "stale_error" : "error", updatedAtMs: prev.updatedAtMs,
      lastAttemptAtMs: ts, cooldownUntilMs: ts + cooldownMs,
      backoffUntilMs: isBackoff ? (ts + NativeHost.errorBackoffMs) : 0,
      accountPath: prev.accountPath, profileDir: bound, planTier: prev.planTier, items: prevItems,
      summaryLines: prevItems.isEmpty ? prev.summaryLines : [], errorCode: errCode,
      errorText: String((redErr.isEmpty ? "本次刷新未成功，稍后可重试" : redErr).prefix(120)),
      source: msg.source ?? "chrome_bridge")
    saveBoundSnapshot(next)
    writeHostState(connected: true)
    if !isPassive {
      flushSockets(
        SocketReply(
          status: "error", errorCode: errCode, retryAfterSec: Int(ceil(lockMs / 1000.0)),
          snapshot: next))
    }
    sendState(type: "state_sync")
  }

  func cleanupAndExit(_ code: Int32) -> Never {
    if !exiting {
      exiting = true
      clearInFlight()
      heartbeatTimer?.cancel()
      acceptSource?.cancel()
      flushSockets(
        SocketReply(status: "disconnected", errorCode: nil, retryAfterSec: nil, snapshot: nil),
        synchronous: true)
      if listenFD >= 0 {
        Darwin.close(listenFD)
        listenFD = -1
      }
      _ = Darwin.unlink(hostInfoURL.path)
      _ = Darwin.unlink(socketURL.path)
    }
    Darwin.exit(code)
  }
}
