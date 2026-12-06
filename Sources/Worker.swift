import AppKit
import ApplicationServices
import Darwin
import Foundation

/// What a process may do under macOS's privacy grants.
struct Access: Equatable {
  var accessibility = false
  var screenRecording = false

  @MainActor static func current() -> Access {
    Access(accessibility: AXIsProcessTrusted(), screenRecording: CGPreflightScreenCaptureAccess())
  }

  var json: [String: Any] { ["accessibility": accessibility, "screen_recording": screenRecording] }
}

/// Whether work has to move from this process to the detached instance. It is decided by what
/// actually happened, never guessed in advance: a command runs here first, and only a missing
/// macOS grant sends it elsewhere, so a bad argument is still reported as a bad argument.
enum Handoff {
  private static func needsGuiApproval(code: String?, message: String?) -> Bool {
    guard code == "appApprovalDenied", NSApp == nil, let message else { return false }
    return message.contains("no GUI session")
  }

  /// A failure that means this process lacks a grant (or needs the GUI app to show an approval prompt).
  static func needed(for error: Error) -> Bool {
    guard let err = error as? FreeSkyError else { return false }
    return err.code == "permissionsNotGranted" || needsGuiApproval(code: err.code, message: err.message)
  }

  /// A result that reports a grant this process lacked, as an observation without its screenshot does.
  static func needed(forWarnings warnings: Any?) -> Bool {
    (warnings as? [[String: Any]])?.contains { ($0["code"] as? String) == "permissionsNotGranted" } ?? false
  }

  /// A tool result for the model: an error about a grant, or a success that warns about one.
  static func needed(forResponse response: [String: Any]?) -> Bool {
    guard let result = response?["result"] as? [String: Any], let blocks = result["content"] as? [[String: Any]] else { return false }
    let decoded = blocks.compactMap { block -> [String: Any]? in
      guard block["type"] as? String == "text" else { return nil }
      return Json.object(block["text"] as? String ?? "")
    }
    if result["isError"] as? Bool == true {
      return decoded.contains {
        let code = $0["code"] as? String
        return code == "permissionsNotGranted" || needsGuiApproval(code: code, message: $0["message"] as? String)
      }
    }
    return decoded.contains { needed(forWarnings: $0["warnings"]) }
  }
}

/// Reads newline-delimited frames from a socket in chunks; a byte at a time would be too slow
/// for a screenshot.
struct LineReader {
  private var buffer = Data()
  private var parsed = 0
  static let limit = 64 << 20

  mutating func feed(_ chunk: Data) { buffer.append(chunk) }

  mutating func next() throws -> String? {
    if buffer.count - parsed > LineReader.limit {
      throw FreeSkyError("workerUnavailable", "A frame to or from FreeSky's background instance exceeded 64 MiB.")
    }
    guard let end = buffer[parsed...].firstIndex(of: 0x0A) else { return nil }
    let line = String(decoding: buffer[parsed..<end], as: UTF8.self)
    parsed = end + 1
    if parsed > 1 << 20 {
      buffer.removeFirst(parsed)
      parsed = 0
    }
    return line
  }
}

/// Unix domain socket calls, with the constants macOS documents but does not export to Swift.
enum Socket {
  private static let localLevel: Int32 = 0  // SOL_LOCAL
  private static let peerProcess: Int32 = 2  // LOCAL_PEERPID

  static func address(_ path: String) throws -> sockaddr_un {
    let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    guard path.utf8.count < capacity else {
      throw FreeSkyError("workerUnavailable", "The socket path does not fit a Unix socket: \(path)")
    }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    _ = withUnsafeMutablePointer(to: &address.sun_path) {
      $0.withMemoryRebound(to: CChar.self, capacity: capacity) { strncpy($0, path, capacity - 1) }
    }
    return address
  }

  static func noBrokenPipe(_ descriptor: Int32) {
    var on: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  }

  static func setTimeout(_ descriptor: Int32, option: Int32, seconds: Int) {
    var timeout = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  /// Connects and returns the descriptor, or the errno that stopped it.
  static func connect(_ path: String) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw FreeSkyError("workerUnavailable", "Could not create a socket (errno \(errno)).") }
    var address = try address(path)
    let status = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard status == 0 else {
      let reason = errno
      close(descriptor)
      throw FreeSkyError("workerNotRunning", "Nothing listens at the socket.", details: ["errno": Int(reason)])
    }
    noBrokenPipe(descriptor)
    setTimeout(descriptor, option: SO_SNDTIMEO, seconds: 30)
    setTimeout(descriptor, option: SO_RCVTIMEO, seconds: 60)
    return descriptor
  }

  /// Binds and listens; nil when another instance already owns the socket.
  static func listen(_ path: String) throws -> Int32? {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw FreeSkyError("workerUnavailable", "Could not create a socket (errno \(errno)).") }
    var address = try address(path)
    let status = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard status == 0 else {
      let reason = errno
      close(descriptor)
      if reason == EADDRINUSE { return nil }
      throw FreeSkyError("workerUnavailable", "Could not bind the socket (errno \(reason)).")
    }
    guard Darwin.listen(descriptor, 8) == 0 else {
      let reason = errno
      close(descriptor)
      throw FreeSkyError("workerUnavailable", "Could not listen on the socket (errno \(reason)).")
    }
    noBrokenPipe(descriptor)
    return descriptor
  }

  /// The process at the other end, as the kernel reports it.
  static func peer(of descriptor: Int32) -> pid_t? {
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(descriptor, localLevel, peerProcess, &pid, &length) == 0, pid > 0 else { return nil }
    return pid
  }

  /// The effective user ID of the peer connected to a Unix domain socket.
  static func peerUid(of descriptor: Int32) -> uid_t? {
    var euid: uid_t = 0
    var egid: gid_t = 0
    guard getpeereid(descriptor, &euid, &egid) == 0 else { return nil }
    return euid
  }

  static func write(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
      var offset = 0
      while offset < data.count {
        let written = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), data.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          throw FreeSkyError("workerUnavailable", "The connection to FreeSky's background instance broke (errno \(errno)).")
        }
        offset += written
      }
    }
  }

  static func read(_ descriptor: Int32, into reader: inout LineReader) throws -> Bool {
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    let count = Darwin.read(descriptor, &chunk, chunk.count)
    if count < 0 {
      if errno == EINTR { return true }
      if errno == EAGAIN || errno == EWOULDBLOCK {
        throw FreeSkyError("workerUnavailable", "Timed out waiting for FreeSky's background instance.")
      }
      return false
    }
    if count == 0 { return false }
    reader.feed(Data(chunk[0..<count]))
    return true
  }
}

/// The detached FreeSky.
///
/// macOS judges a program's privacy grants by the app that launched it, so a freesky started
/// by a terminal or an agent host inherits that app's grants. A FreeSky opened as its own app
/// is judged by FreeSky's own grants, so any freesky can hand it the work it cannot do itself.
/// The detached instance starts on demand, exits after a quiet period, and checks the caller
/// allowlist again against the process that connected, so nothing reaches it by bypassing freesky.
enum Worker {
  /// How long the detached instance waits to be started, and how long it stays up unused.
  static let startTimeout: TimeInterval = 12
  static let idleExit: TimeInterval = 300

  static func socketPath(_ paths: Paths) -> URL { paths.run.appendingPathComponent("worker.sock") }
  static func lockPath(_ paths: Paths) -> URL { paths.run.appendingPathComponent("worker.lock") }
  static func logPath(_ paths: Paths) -> URL { paths.run.appendingPathComponent("worker.log") }

  @MainActor private static var activeSocket: (listener: Int32, path: String)?
  @MainActor private static var embeddedTask: Task<Void, Never>?
  @MainActor private static var embeddedPaths: Paths?
  @MainActor private static var serveDelegate: ServeAppDelegate?
  @MainActor private static var appPumpTimer: Timer?

  /// Quick connect + close probe checking whether a live worker is currently accepting on `worker.sock`.
  static func isSocketAlive(paths: Paths) -> Bool {
    let path = socketPath(paths).path
    guard FileManager.default.fileExists(atPath: path) else { return false }
    guard let descriptor = try? Socket.connect(path) else { return false }
    close(descriptor)
    return true
  }

  /// Closes and unlinks the active listener socket when `SIGTERM`/`SIGINT` arrives.
  @MainActor
  static func cleanupOnSignal() {
    appPumpTimer?.invalidate()
    appPumpTimer = nil
    serveDelegate = nil
    embeddedTask?.cancel()
    embeddedTask = nil
    ControlOverlay.shared.hide()
    if let paths = embeddedPaths {
      ActivityState.clear(at: paths.activity)
      embeddedPaths = nil
    }
    cleanupActiveSocket()
  }

  @MainActor
  private static func cleanupActiveSocket() {
    guard let active = activeSocket else { return }
    activeSocket = nil
    shutdown(active.listener, SHUT_RDWR)
    close(active.listener)
    unlink(active.path)
  }

  // MARK: Client

  private static let lockQueue = DispatchQueue(label: "io.freesky.worker-lock", qos: .userInitiated)

  /// Serializes stale-socket cleanup and worker launch across concurrent callers using `flock`.
  @MainActor
  private static func withLaunchLock<T>(_ paths: Paths, _ body: () async throws -> T) async throws -> T {
    try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let path = lockPath(paths).path
    let fd: Int32 = try await withCheckedThrowingContinuation { continuation in
      lockQueue.async {
        let opened = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
        guard opened >= 0 else {
          continuation.resume(throwing: FreeSkyError("workerUnavailable", "Could not open worker lock file (errno \(errno))."))
          return
        }
        while flock(opened, LOCK_EX) != 0 {
          if errno == EINTR { continue }
          let reason = errno
          close(opened)
          continuation.resume(throwing: FreeSkyError("workerUnavailable", "Could not lock worker lock file (errno \(reason))."))
          return
        }
        continuation.resume(returning: opened)
      }
    }
    defer {
      _ = flock(fd, LOCK_UN)
      close(fd)
    }
    return try await body()
  }

  /// Connects to the detached instance, starting it when it is not running.
  @MainActor
  static func connect(config: AppConfig, paths: Paths) async throws -> WorkerConnection {
    let path = socketPath(paths).path
    if let connection = try await open(path) { return connection }
    return try await withLaunchLock(paths) {
      if let connection = try await open(path) { return connection }
      // Nobody answered while holding the launch lock, so any leftover socket belongs to a dead instance.
      try? FileManager.default.removeItem(atPath: path)
      try launch(config: config, paths: paths)
      let deadline = Date().addingTimeInterval(startTimeout)
      while Date() < deadline {
        if let connection = try await open(path) { return connection }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      throw FreeSkyError(
        "workerUnavailable",
        "FreeSky's background instance did not start within \(Int(startTimeout)) seconds. Its log is at \(logPath(paths).path).",
        details: ["log": logPath(paths).path]
      )
    }
  }

  /// Stops the detached instance. It also leaves by itself after `idleExit`; this is for whoever
  /// wants to be sure it is gone now, whatever build it is.
  @MainActor
  static func stop(paths: Paths) async throws -> [String: Any] {
    let path = socketPath(paths).path
    guard let descriptor = try? Socket.connect(path) else { return ["ok": true, "was_running": false] }
    let connection = WorkerConnection(descriptor: descriptor)
    _ = try await connection.call("shutdown", ["reason": "stop"])
    // The instance exits as soon as it has answered. It has, when nothing accepts on the socket any more.
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline, let probe = try? Socket.connect(path) {
      close(probe)
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let stillRunning: Bool
    if let probe = try? Socket.connect(path) {
      close(probe)
      stillRunning = true
    } else {
      stillRunning = false
    }
    return ["ok": !stillRunning, "was_running": true]
  }

  /// Runs a command line in the detached instance and returns what it printed.
  @MainActor
  static func run(_ arguments: [String], config: AppConfig, paths: Paths) async throws -> FreeSky.Output {
    let connection = try await connect(config: config, paths: paths)
    guard connection.status.accessibility else { throw Remediation.denied(Permission.accessibility, launcher: nil) }
    let result = try await connection.call("cli", ["arguments": arguments])
    if let object = result["json"] as? [String: Any] { return .json(object) }
    if let text = result["text"] as? String { return .text(text) }
    return .nothing
  }

  /// Runs a command line in the detached instance only when the instance actually holds the needed
  /// grants (e.g. Screen Recording for a warning-only handoff), returning nil otherwise so the caller
  /// can keep its already-succeeded local result.
  @MainActor
  static func runIfCapable(
    _ arguments: [String], requireScreenRecording: Bool, config: AppConfig, paths: Paths
  ) async throws -> FreeSky.Output? {
    let connection = try await connect(config: config, paths: paths)
    if !connection.status.accessibility || (requireScreenRecording && !connection.status.screenRecording) {
      _ = try await connection.refresh()
    }
    guard connection.status.accessibility else { return nil }
    if requireScreenRecording, !connection.status.screenRecording { return nil }
    let result = try await connection.call("cli", ["arguments": arguments])
    if let object = result["json"] as? [String: Any] { return .json(object) }
    if let text = result["text"] as? String { return .text(text) }
    return .nothing
  }

  /// Asks the detached instance to show macOS's permission prompts, which are attributed to FreeSky there,
  /// and reports what it then has.
  @MainActor
  static func request(config: AppConfig, paths: Paths, accessibility: Bool, screenRecording: Bool) async throws -> Access {
    let connection = try await connect(config: config, paths: paths)
    let result = try await connection.call("request", ["accessibility": accessibility, "screen_recording": screenRecording])
    return Access(accessibility: result["accessibility"] as? Bool ?? false, screenRecording: result["screen_recording"] as? Bool ?? false)
  }

  /// Asks the detached instance whether accessibility reads really work there, which is more
  /// than macOS saying the grant is on.
  @MainActor
  static func selfcheck(config: AppConfig, paths: Paths) async throws -> [String: Any] {
    let connection = try await connect(config: config, paths: paths)
    return try await connection.call("selfcheck")
  }

  /// One open connection; nil when nothing is listening, the handshake broke mid-shutdown, or an
  /// instance of another build answered. The build that counts is the one in FreeSky's app bundle
  /// on disk, not the one this process started from.
  @MainActor
  private static func open(_ path: String) async throws -> WorkerConnection? {
    let descriptor: Int32
    do {
      descriptor = try Socket.connect(path)
    } catch let error as FreeSkyError where error.code == "workerNotRunning" {
      return nil
    }
    let connection = WorkerConnection(descriptor: descriptor)
    let hello: [String: Any]
    do {
      hello = try await connection.refresh()
    } catch let error as FreeSkyError where error.code == "workerUnavailable" || error.code == "workerNotRunning" {
      return nil
    }
    if let build = hello["build"] as? String, build == FreeSky.installedBuild { return connection }
    // A detached instance of another build is still running; let it go so this one can take its place.
    _ = try? await connection.call("shutdown")
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
      guard let probe = try? Socket.connect(path) else { break }
      close(probe)
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return nil
  }

  /// Opens FreeSky's own app bundle through LaunchServices, which makes the new instance responsible for itself.
  @MainActor
  private static func launch(config: AppConfig, paths: Paths) throws {
    guard let bundle = FreeSky.appBundle() else {
      throw FreeSkyError(
        "workerUnavailable",
        "FreeSky is running as a bare executable, so it cannot open itself as an app to use its own privacy grants. "
          + "Install it with scripts/install.sh and start it from FreeSky.app."
      )
    }
    try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [
      "-n", "-g",
      "--env", "FREESKY_HOME=\(paths.root.path)", "--env", "FREESKY_CONFIG=\(paths.configFile.path)",
      "--stdout", logPath(paths).path, "--stderr", logPath(paths).path,
      bundle.path, "--args", "serve",
    ]
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      throw FreeSkyError("workerUnavailable", "FreeSky could not open its own app: \(error.localizedDescription)")
    }
    guard process.terminationStatus == 0 else {
      throw FreeSkyError("workerUnavailable", "macOS did not open FreeSky's app (exit \(process.terminationStatus)). Its log is at \(logPath(paths).path).")
    }
  }

  // MARK: Server

  /// Owns one accepted client socket: serializes all writes and defers `close()` until
  /// both the reader has reached EOF and every queued/in-flight write has finished.
  private final class ClientChannel: @unchecked Sendable {
    let descriptor: Int32
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "io.freesky.worker.write", qos: .userInitiated)
    private var readerDone = false
    private var pendingWrites = 0
    private var closed = false

    init(descriptor: Int32) { self.descriptor = descriptor }

    func retainForReply() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard !closed else { return false }
      pendingWrites += 1
      return true
    }

    func send(_ data: Data) {
      writeQueue.async {
        if !self.isClosed { try? Socket.write(data, to: self.descriptor) }
        self.releaseReply()
      }
    }

    func sendSynchronously(_ data: Data) {
      writeQueue.sync {
        if !self.isClosed { try? Socket.write(data, to: self.descriptor) }
      }
      releaseReply()
    }

    func markReaderDone() {
      lock.lock()
      readerDone = true
      let shouldClose = !closed && pendingWrites == 0
      if shouldClose { closed = true }
      lock.unlock()
      if shouldClose { close(descriptor) }
    }

    private var isClosed: Bool {
      lock.lock()
      defer { lock.unlock() }
      return closed
    }

    private func releaseReply() {
      lock.lock()
      pendingWrites = max(0, pendingWrites - 1)
      let shouldClose = !closed && readerDone && pendingWrites == 0
      if shouldClose { closed = true }
      lock.unlock()
      if shouldClose { close(descriptor) }
    }
  }

  /// One request as it arrives from a client, with the peer ancestry captured at `accept()`.
  private struct Incoming: @unchecked Sendable {
    let line: String
    let peer: pid_t
    let caller: [ProcessFacts]
    let channel: ClientChannel
  }

  /// MainActor-isolated activity tracker for idle exit.
  @MainActor
  private final class Activity {
    var last = Date()
    var inFlight = 0
    var uiAttached = false
  }

  /// Minimal `NSApplicationDelegate` for standalone `freesky serve`: clicking `FreeSky.app`
  /// while the worker is running surfaces the menu bar UI instead of failing with LaunchServices -600.
  @MainActor
  private final class ServeAppDelegate: NSObject, NSApplicationDelegate {
    private let paths: Paths
    private let onReopen: () -> Void

    init(paths: Paths, onReopen: @escaping () -> Void) {
      self.paths = paths
      self.onReopen = onReopen
      super.init()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
      onReopen()
      MenuBarApp.attachStatusItem(paths: paths)
      return true
    }
  }

  /// Accepts connections on `listener` on a background queue and streams each JSON line to the MainActor.
  private static func makeAcceptStream(listener: Int32) -> AsyncStream<Incoming> {
    let (requests, continuation) = AsyncStream<Incoming>.makeStream()
    let queue = DispatchQueue(label: "io.freesky.worker", qos: .utility, attributes: .concurrent)
    let myUid = geteuid()
    queue.async {
      while true {
        let client = accept(listener, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          break
        }
        guard let peerUid = Socket.peerUid(of: client), peerUid == myUid else {
          close(client)
          continue
        }
        Socket.noBrokenPipe(client)
        Socket.setTimeout(client, option: SO_SNDTIMEO, seconds: 30)
        let peer = Socket.peer(of: client) ?? 0
        // Capture caller ancestry at accept() before a short-lived peer can exit.
        let caller = peer > 0 ? Callers.chain(from: peer) : []
        let channel = ClientChannel(descriptor: client)
        // Each connection is read on its own turn of the queue, so one idle client never blocks another.
        queue.async {
          var reader = LineReader()
          var open = true
          while open {
            do {
              open = try Socket.read(client, into: &reader)
              while let line = try reader.next() {
                if channel.retainForReply() {
                  continuation.yield(Incoming(line: line, peer: peer, caller: caller, channel: channel))
                }
              }
            } catch {
              open = false
            }
          }
          channel.markReaderDone()
        }
      }
      continuation.finish()
    }
    return requests
  }

  /// Starts the worker IPC server embedded inside `MenuBarApp`'s active `MainActor`/`RunLoop`.
  /// Never calls `RunLoop.main.run()` and never idle-exits the Menu Bar app.
  /// Returns `false` if another live worker is already serving `worker.sock` or binding failed.
  @MainActor
  static func startEmbedded(paths: Paths) -> Bool {
    if embeddedTask != nil, activeSocket != nil { return true }
    do {
      try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      return false
    }
    let lockFd = Darwin.open(lockPath(paths).path, O_CREAT | O_RDWR, 0o600)
    if lockFd >= 0 {
      while flock(lockFd, LOCK_EX) != 0 {
        if errno == EINTR { continue }
        break
      }
    }
    defer {
      if lockFd >= 0 {
        _ = flock(lockFd, LOCK_UN)
        close(lockFd)
      }
    }

    if isSocketAlive(paths: paths) { return false }
    let path = socketPath(paths).path
    try? FileManager.default.removeItem(atPath: path)
    umask(0o077)
    guard let listener = try? Socket.listen(path) else { return false }

    activeSocket = (listener, path)
    embeddedPaths = paths
    log(paths, "listening embedded (pid \(getpid()), version \(freeskyVersion))")

    let requests = makeAcceptStream(listener: listener)
    let activity = Activity()
    embeddedTask = Task { @MainActor in
      for await request in requests {
        if Task.isCancelled { break }
        let frame = Json.object(request.line) ?? [:]
        let handled = await dispatch(frame, peer: request.peer, caller: request.caller, paths: paths, activity: activity)
        let reply = Data((String(decoding: Json.render(handled.reply), as: UTF8.self) + "\n").utf8)
        guard handled.shutdown else {
          request.channel.send(reply)
          continue
        }
        cleanupActiveSocket()
        log(paths, handled.note)
        ControlOverlay.shared.hide()
        ActivityState.clear(at: paths.activity)
        AppFocuses.releaseAll()
        await Task.detached(priority: .userInitiated) {
          request.channel.sendSynchronously(reply)
        }.value
        break
      }
      embeddedTask = nil
      cleanupActiveSocket()
    }
    return true
  }

  /// Stops an embedded worker started by `startEmbedded(paths:)`, closing and removing `worker.sock`.
  @MainActor
  static func stopEmbedded() {
    embeddedTask?.cancel()
    embeddedTask = nil
    cleanupActiveSocket()
    if let paths = embeddedPaths {
      ActivityState.clear(at: paths.activity)
      embeddedPaths = nil
    }
  }

  /// Initializes `NSApplication.shared` (as `.accessory`) only when needed for the non-floating
  /// target-window cursor indicator, interactive per-app approval dialogs, or Finder reopen events
  /// of `FreeSky.app`. Headless bare-executable workers without UI features stay pure CLI processes.
  @MainActor
  private static func ensureAppKitIfNeeded(config: AppConfig, paths: Paths, activity: Activity) {
    guard NSApp == nil else { return }
    guard config.ui.visualIndicator || config.apps.approval == "prompt" || FreeSky.appBundle() != nil else { return }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = ServeAppDelegate(paths: paths) {
      activity.uiAttached = true
    }
    serveDelegate = delegate
    app.delegate = delegate
    app.finishLaunching()
    // Drain AppKit events non-blockingly so target-window cursor overlays, alerts, status items and
    // Finder reopen events work cleanly without blocking Swift concurrency's MainActor executor.
    let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
      MainActor.assumeIsolated {
        guard let runningApp = NSApp else { return }
        while let event = runningApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
          runningApp.sendEvent(event)
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    appPumpTimer = timer
  }

  /// `freesky serve`: answers the other freesky processes until none has needed it for a while.
  static func serve(paths: Paths) async -> Int32 {
    let path = socketPath(paths).path
    let listener: Int32
    do {
      // Ensure the private run directory exists before binding.
      try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      // The socket is removed after a crash; until then only this user may reach it.
      umask(0o077)
      guard let opened = try Socket.listen(path) else { return 0 }
      listener = opened
    } catch {
      try? FileHandle.standardError.write(contentsOf: Data("freesky: \(error.localizedDescription)\n".utf8))
      return 1
    }
    let activity = await MainActor.run { Activity() }
    await MainActor.run {
      activeSocket = (listener, path)
      embeddedPaths = paths
      let config = (try? AppConfig.load(paths)) ?? AppConfig()
      ensureAppKitIfNeeded(config: config, paths: paths, activity: activity)
    }
    log(paths, "listening (pid \(getpid()), version \(freeskyVersion))")

    let requests = makeAcceptStream(listener: listener)

    // Requests are answered one at a time: two actions interleaving on the main actor could race an app.
    let clock = Task { @MainActor in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 30_000_000_000)
        guard !Task.isCancelled else { break }
        if !activity.uiAttached && activity.inFlight == 0 && Date().timeIntervalSince(activity.last) >= idleExit {
          appPumpTimer?.invalidate()
          appPumpTimer = nil
          serveDelegate = nil
          ControlOverlay.shared.hide()
          ActivityState.clear(at: paths.activity)
          cleanupActiveSocket()
          log(paths, "idle, exiting")
          AppFocuses.shutdown()
          exit(0)
        }
      }
    }
    for await request in requests {
      let frame = Json.object(request.line) ?? [:]
      let handled = await dispatch(frame, peer: request.peer, caller: request.caller, paths: paths, activity: activity)
      let reply = Data((String(decoding: Json.render(handled.reply), as: UTF8.self) + "\n").utf8)
      guard handled.shutdown else {
        request.channel.send(reply)
        continue
      }
      clock.cancel()
      let note = handled.note
      await MainActor.run {
        appPumpTimer?.invalidate()
        appPumpTimer = nil
        serveDelegate = nil
        ControlOverlay.shared.hide()
        ActivityState.clear(at: paths.activity)
        cleanupActiveSocket()
        log(paths, note)
        AppFocuses.shutdown()
      }
      // Write the shutdown acknowledgement synchronously before returning so `freesky stop` never races `exit(0)`.
      await Task.detached(priority: .userInitiated) {
        request.channel.sendSynchronously(reply)
      }.value
      return 0
    }
    clock.cancel()
    await MainActor.run {
      appPumpTimer?.invalidate()
      appPumpTimer = nil
      serveDelegate = nil
      ControlOverlay.shared.hide()
      ActivityState.clear(at: paths.activity)
      cleanupActiveSocket()
    }
    return 0
  }

  /// What becomes of one request: the reply for the client, and whether the instance should then exit.
  private struct Handled {
    var reply: [String: Any]
    var shutdown = false
    /// What the log says when this request ends the instance.
    var note = ""
  }

  @MainActor
  private static func dispatch(
    _ frame: [String: Any], peer: pid_t, caller: [ProcessFacts], paths: Paths, activity: Activity
  ) async -> Handled {
    activity.inFlight += 1
    activity.last = Date()
    if let config = try? AppConfig.load(paths) {
      ensureAppKitIfNeeded(config: config, paths: paths, activity: activity)
      if !config.ui.visualIndicator {
        ControlOverlay.shared.hide()
      }
    }
    defer {
      activity.inFlight -= 1
      activity.last = Date()
    }
    return await handle(frame, peer: peer, caller: caller, paths: paths)
  }

  /// Extracts initial activity metadata from an incoming remote CLI/MCP frame targeting an app.
  private static func remoteActivity(for frame: [String: Any]) -> ActivityState? {
    let method = frame["method"] as? String ?? ""
    if method == "cli", let arguments = frame["arguments"] as? [String],
       let options = try? FreeSky.Options(arguments),
       let command = options.positional.first,
       let app = options.string("app")
    {
      return ActivityState(active: true, appName: app, bundleId: nil, pid: nil, action: command)
    }
    if method == "mcp",
       let request = frame["request"] as? [String: Any],
       (request["method"] as? String) == "tools/call",
       let params = request["params"] as? [String: Any],
       let toolName = params["name"] as? String,
       let args = params["arguments"] as? [String: Any],
       let app = nonEmpty(args["app"] as? String)
    {
      return ActivityState(active: true, appName: app, bundleId: nil, pid: nil, action: toolName)
    }
    return nil
  }

  /// Answers one frame with `{"id": …, "result": …}` or `{"id": …, "error": …}`.
  /// Reloads `config.json` on each request so live config changes take effect immediately.
  @MainActor
  private static func handle(_ frame: [String: Any], peer: pid_t, caller: [ProcessFacts], paths: Paths) async -> Handled {
    let id: Any = frame["id"] ?? NSNull()
    func answer(_ result: [String: Any], shutdown: Bool = false, note: String = "") -> Handled {
      Handled(reply: ["id": id, "result": result], shutdown: shutdown, note: note)
    }
    let initialActivity = remoteActivity(for: frame)
    if let initialActivity { ActivityState.write(initialActivity, to: paths.activity) }
    defer {
      if initialActivity != nil { ActivityState.clear(at: paths.activity) }
    }
    do {
      switch frame["method"] as? String ?? "" {
      case "hello":
        return answer(["version": freeskyVersion, "build": FreeSky.build, "pid": Int(getpid())].merging(Access.current().json) { _, new in new })
      case "cli":
        let config = try AppConfig.load(paths)
        try Commands.authorize(config, chain: caller)
        guard let arguments = frame["arguments"] as? [String] else { throw FreeSkyError("invalidArgument", "arguments is required.") }
        let options = try FreeSky.Options(arguments)
        let output = try await FreeSky.executeLocally(options.positional.first ?? "", options, paths, caller: caller)
        var result: [String: Any] = [:]
        switch output {
        case .json(let object): result["json"] = object
        case .text(let text): result["text"] = text
        case .nothing: break
        }
        return answer(result)
      case "mcp":
        let config = try AppConfig.load(paths)
        try Commands.authorize(config, chain: caller)
        guard let request = frame["request"] as? [String: Any] else { throw FreeSkyError("invalidArgument", "request is required.") }
        let response = await McpServer.handle(request: request, config: config, paths: paths, caller: caller)
        return answer(["response": response ?? NSNull()])
      case "selfcheck":
        // Same-UID diagnostics are always allowed so `freesky doctor` works regardless of caller allowlist.
        return answer(Access.current().json.merging(Commands.readability()) { _, new in new }.merging(["event_taps": Settle.canWatch(), "focus_taps": FocusStealPreventer.canHoldBack()]) { _, new in new })
      case "request":
        // Same-UID permission prompts are always allowed so `freesky doctor --request-*` works before allowlisting.
        if frame["accessibility"] as? Bool == true {
          _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if frame["screen_recording"] as? Bool == true { _ = Capture.request() }
        return answer(Access.current().json)
      case "shutdown":
        // Same-UID stop / build-upgrade retirement is always allowed.
        let stopped = frame["reason"] as? String == "stop"
        return answer([:], shutdown: true, note: stopped ? "stopped by `freesky stop`" : "retired: a detached instance of another build takes over")
      default:
        throw FreeSkyError("invalidArgument", "Unknown request '\(frame["method"] as? String ?? "")'.")
      }
    } catch {
      let reported = error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)
      if reported.code == "callerNotAllowed", let first = caller.first {
        log(paths, "refused pid \(peer) (\(first.name ?? "?"))")
      }
      return Handled(reply: ["id": id, "error": reported.json])
    }
  }

  private static func log(_ paths: Paths, _ message: String) {
    let url = logPath(paths)
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8))
  }
}

/// A client's connection to the detached instance: one request in flight at a time, each a
/// single line, answered by a single line. Blocking I/O runs on a private serial queue.
@MainActor
final class WorkerConnection {
  private final class ReaderBox: @unchecked Sendable {
    var reader = LineReader()
  }

  private let descriptor: Int32
  private let queue = DispatchQueue(label: "io.freesky.worker-client", qos: .userInitiated)
  private let readerBox = ReaderBox()
  private var nextId = 1
  /// What the detached instance last reported about itself and its grants.
  fileprivate(set) var status = Access()
  fileprivate(set) var pid: pid_t = 0
  fileprivate(set) var build = ""

  fileprivate init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { close(descriptor) }

  /// Asks the instance what build it runs and what it has. A grant can arrive while a session is
  /// open, so what was heard once is asked again whenever it was not enough.
  func refresh() async throws -> [String: Any] {
    let hello = try await call("hello")
    status = Access(accessibility: hello["accessibility"] as? Bool ?? false, screenRecording: hello["screen_recording"] as? Bool ?? false)
    pid = pid_t(truncatingIfNeeded: hello["pid"] as? Int ?? 0)
    build = hello["build"] as? String ?? ""
    return hello
  }

  func call(_ method: String, _ parameters: [String: Any] = [:]) async throws -> [String: Any] {
    let id = nextId
    nextId += 1
    var frame: [String: Any] = ["id": id, "method": method]
    for (key, value) in parameters { frame[key] = value }
    let line = String(decoding: Json.render(frame), as: UTF8.self) + "\n"
    let descriptor = self.descriptor
    let box = self.readerBox
    return try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(with: Result {
          try Socket.write(Data(line.utf8), to: descriptor)
          while true {
            if let answer = try box.reader.next() { return try WorkerConnection.unwrap(answer, id: id) }
            guard try Socket.read(descriptor, into: &box.reader) else {
              throw FreeSkyError("workerUnavailable", "The connection to FreeSky's background instance closed.")
            }
          }
        })
      }
    }
  }

  nonisolated private static func unwrap(_ line: String, id: Int) throws -> [String: Any] {
    guard let frame = Json.object(line), (frame["id"] as? Int) == id else {
      throw FreeSkyError("workerUnavailable", "FreeSky's background instance sent an unreadable answer.")
    }
    if let error = frame["error"] as? [String: Any] { throw FreeSkyError(json: error) }
    return frame["result"] as? [String: Any] ?? [:]
  }
}
