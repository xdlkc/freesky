import AppKit
import Darwin
import Foundation

struct ProcessFacts {
  let pid: pid_t
  let ppid: pid_t
  let executable: String?
  let bundleIdentifier: String?
  let name: String?
}

/// FreeSky is open to any process running as you only when you say so. By
/// default a caller is admitted when one of its ancestors is on the allowlist,
/// which replaces the vendor identity check with one you control.
enum Callers {
  static func executablePath(_ pid: pid_t) -> String? {
    // proc_pidpath's buffer size is 4 * MAXPATHLEN; the macro is not exposed to Swift.
    let capacity = 4 * 1024
    var buffer = [CChar](repeating: 0, count: capacity)
    let length = proc_pidpath(pid, &buffer, UInt32(capacity))
    guard length > 0 else { return nil }
    return String(cString: buffer)
  }

  static func parentPid(_ pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return pid_t(info.pbi_ppid)
  }

  static func ownExecutable() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return "" }
    return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
  }

  static func canonical(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().path
  }

  static func facts(_ pid: pid_t) -> ProcessFacts? {
    let application = NSRunningApplication(processIdentifier: pid)
    let executable = executablePath(pid)
    guard executable != nil || application != nil else { return nil }
    return ProcessFacts(
      pid: pid,
      ppid: parentPid(pid) ?? 0,
      executable: executable,
      // A helper inside an app bundle is not a running application itself; it still belongs to that app.
      bundleIdentifier: application?.bundleIdentifier ?? executable.flatMap(bundleIdentifierAround),
      name: application?.localizedName ?? executable.map { ($0 as NSString).lastPathComponent }
    )
  }

  /// The bundle identifier of the `.app` that contains an executable, if any.
  static func bundleIdentifierAround(_ executable: String) -> String? {
    guard executable.hasPrefix("/"), let range = executable.range(of: ".app/Contents/") else { return nil }
    return Bundle(url: URL(fileURLWithPath: String(executable[..<range.lowerBound]) + ".app", isDirectory: true))?.bundleIdentifier
  }

  private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
  private static let responsibleFn: ResponsibleFn? = {
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    guard let symbol = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(symbol, to: ResponsibleFn.self)
  }()

  /// The app macOS holds responsible for FreeSky when that is not FreeSky itself:
  /// the terminal or agent host that started it. Privacy grants are checked against it.
  static func launcher() -> ProcessFacts? {
    guard let fn = responsibleFn else { return nil }
    let pid = fn(getpid())
    guard pid > 0, pid != getpid() else { return nil }
    return facts(pid)
  }

  /// The process chain from `pid` up to launchd; by default from FreeSky itself.
  static func chain(from pid: pid_t = getpid(), maxDepth: Int = 32) -> [ProcessFacts] {
    var chain: [ProcessFacts] = []
    var seen = Set<pid_t>()
    var current = pid
    while current > 0, chain.count < maxDepth, !seen.contains(current) {
      seen.insert(current)
      guard let facts = facts(current) else { break }
      chain.append(facts)
      guard facts.ppid > 0 else { break }
      current = facts.ppid
    }
    return chain
  }

  static func describe(_ chain: [ProcessFacts]) -> [[String: Any]] {
    chain.map { process in
      var entry: [String: Any] = ["pid": Int(process.pid), "name": process.name ?? ""]
      if let executable = process.executable { entry["executable"] = executable }
      if let bundle = process.bundleIdentifier { entry["bundle_identifier"] = bundle }
      return entry
    }
  }

  /// An entry is a bundle identifier, or an executable path (a directory admits everything inside it).
  static func entry(_ pattern: String, matches process: ProcessFacts) -> Bool {
    let trimmed = pattern.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return false }
    if !trimmed.hasPrefix("/") && !trimmed.hasPrefix("~") {
      return Match.bundle(trimmed, [process.bundleIdentifier])
    }
    let wanted = canonical((trimmed as NSString).expandingTildeInPath)
    guard var path = process.executable else { return false }
    path = canonical(path)
    return path == wanted || path.hasPrefix(wanted.hasSuffix("/") ? wanted : wanted + "/")
  }

  /// nil admits the caller; otherwise the error explains how to admit it.
  /// launchd starts FreeSky when it is opened as an app; it is the system, not an agent, so it is no caller.
  static func evaluate(_ config: AppConfig, chain: [ProcessFacts] = chain(), own: String = ownExecutable()) -> FreeSkyError? {
    if config.callers.mode.trimmingCharacters(in: .whitespaces).lowercased() == "open" { return nil }
    let others = chain.filter { process in
      guard process.pid != 1 else { return false }
      guard let executable = process.executable else { return true }
      return canonical(executable) != own
    }
    for process in others {
      if config.callers.allow.contains(where: { entry($0, matches: process) }) { return nil }
    }
    let names = others.map { "\($0.name ?? "?") (\($0.executable ?? $0.bundleIdentifier ?? "pid \($0.pid)"))" }.joined(separator: " ← ")
    return FreeSkyError(
      "callerNotAllowed",
      others.isEmpty
        ? "FreeSky was started by launchd directly, so there is no agent to allowlist. Run `freesky callers mode open` or set callers.mode to \"open\" in the FreeSky config to admit it."
        : "The process that called FreeSky is not on your allowlist: \(names). "
          + "Run `freesky callers allow <bundle identifier or executable path>` for the agent that should use Computer Use, "
          + "or run `freesky callers mode open` to admit every process running as you.",
      details: [
        "callers": describe(chain),
        "allow": config.callers.allow,
        "mode": config.callers.mode,
      ]
    )
  }
}
