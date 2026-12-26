import CoreGraphics
import Foundation

let freeskyVersion = "0.1.0"
let freeskyBundleIdentifier = "io.freesky.FreeSky"

/// Stable machine-readable error codes reported in `FreeSkyError.code`.
enum ErrorCode: String, Codable, Sendable {
  case internalError
  case invalidArgument
  case invalidApp
  case appNotAllowed
  case callerNotAllowed
  case permissionsNotGranted
  case screenLocked
  case windowNotFound
  case noWindow
  case windowUnavailable
  case accessibilityError
  case captureFailed
  case snapshotRequired
  case staleElementIndex
  case actionFailed
  case foregroundUnavailable
  case configurationInvalid
  case workerUnavailable
  case pointCovered
  case userStoppedSession
  case userIntervened
  case appApprovalDenied
}

/// Every failure FreeSky reports to an agent. `code` is stable; `message`
/// explains what to do next.
struct FreeSkyError: Error, @unchecked Sendable {
  let code: String
  let message: String
  var details: [String: Any]?

  init(_ code: String, _ message: String, details: [String: Any]? = nil) {
    self.code = code
    self.message = message
    self.details = details
  }

  init(_ code: ErrorCode, _ message: String, details: [String: Any]? = nil) {
    self.code = code.rawValue
    self.message = message
    self.details = details
  }

  /// Rebuilds an error that crossed a process boundary as JSON.
  init(json object: [String: Any]) {
    code = object["code"] as? String ?? "internalError"
    message = object["message"] as? String ?? ""
    var rest = object
    rest.removeValue(forKey: "code")
    rest.removeValue(forKey: "message")
    details = rest.isEmpty ? nil : rest
  }

  var json: [String: Any] {
    var object: [String: Any] = ["code": code, "message": message]
    for (key, value) in details ?? [:] { object[key] = value }
    return object
  }
}

enum Json {
  static func render(_ object: Any, pretty: Bool = false) -> Data {
    var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
    if pretty { options.insert(.prettyPrinted) }
    // Agents always need a JSON reply, even when a nested value carries a non-finite float.
    let target = JSONSerialization.isValidJSONObject(object) ? object : sanitize(object)
    guard JSONSerialization.isValidJSONObject(target) else { return Data("{}".utf8) }
    return (try? JSONSerialization.data(withJSONObject: target, options: options)) ?? Data("{}".utf8)
  }

  private static func sanitize(_ value: Any) -> Any {
    if let dict = value as? [String: Any] {
      return dict.mapValues(sanitize)
    }
    if let array = value as? [Any] {
      return array.map(sanitize)
    }
    if let number = value as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
      return number.doubleValue.isFinite ? number : NSNull()
    }
    if let d = value as? Double { return d.isFinite ? d : NSNull() }
    if let f = value as? Float { return f.isFinite ? f : NSNull() }
    return value
  }

  static func object(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
  }
}

/// The macOS permissions FreeSky needs, named the way results report them.
enum Permission {
  static let accessibility = "accessibility"
  static let screenRecording = "screen_recording"
}

/// What to do when macOS has not granted a permission. The same text serves
/// the command line, the MCP tools and `freesky doctor`.
///
/// macOS checks a grant against the app that launched FreeSky, so when that is
/// another app the instruction names it. `launcher` is that app's name, or nil
/// when FreeSky was launched as its own app.
enum Remediation {
  /// macOS 27 renamed the setting that grants access to the Accessibility API.
  private static var controlSetting: String {
    ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
  }

  static func accessibility(launcher: String?) -> String {
    instruction(launcher, setting: controlSetting, option: "--request-accessibility")
  }

  static func screenRecording(launcher: String?) -> String {
    instruction(launcher, setting: "Screen Recording", option: "--request-screen-recording")
      + " Until then, call get_app_state with screenshot false."
  }

  private static func instruction(_ launcher: String?, setting: String, option: String) -> String {
    let who = launcher ?? "FreeSky"
    let why = launcher.map { "macOS checks this permission against the app that launched FreeSky, here \($0). " } ?? ""
    return "\(why)Open System Settings > Privacy & Security > \(setting) and turn \(who) on, then try again. "
      + "`freesky doctor \(option)` asks macOS to show that setting."
  }

  static func denied(_ permission: String, launcher: String?) -> FreeSkyError {
    FreeSkyError(
      "permissionsNotGranted",
      permission == Permission.screenRecording ? screenRecording(launcher: launcher) : accessibility(launcher: launcher),
      details: ["permission": permission]
    )
  }
}

struct Rect: Codable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double

  init(_ rect: CGRect) {
    x = rect.origin.x
    y = rect.origin.y
    width = rect.width
    height = rect.height
  }

  init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }

  var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
  var json: [String: Any] { ["x": x, "y": y, "width": width, "height": height] }
}

func rectJson(_ rect: CGRect) -> [String: Any] { Rect(rect).json }

func nonEmpty(_ text: String?) -> String? {
  guard let text, !text.isEmpty else { return nil }
  return text
}

/// Where FreeSky keeps its config, snapshots and screenshots. Tests point
/// `FREESKY_HOME` and `FREESKY_CONFIG` at a scratch directory.
struct Paths {
  let root: URL
  let configFile: URL

  static func current() -> Paths {
    let environment = ProcessInfo.processInfo.environment
    let root: URL
    if let override = nonEmpty(environment["FREESKY_HOME"]) {
      root = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
    } else if let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
      root = base.appendingPathComponent("FreeSky", isDirectory: true)
    } else {
      root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".freesky", isDirectory: true)
    }
    let configFile: URL
    if let override = nonEmpty(environment["FREESKY_CONFIG"]) {
      configFile = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
    } else {
      configFile = root.appendingPathComponent("config.json")
    }
    return Paths(root: root, configFile: configFile)
  }

  static func resolve() -> Paths { current() }

  var cache: URL { root.appendingPathComponent("cache", isDirectory: true) }
  var screenshots: URL { root.appendingPathComponent("screenshots", isDirectory: true) }
  /// The detached instance's socket and log; kept private to this user.
  var run: URL { root.appendingPathComponent("run", isDirectory: true) }
  /// Live activity state written while FreeSky is controlling an app.
  var activity: URL { run.appendingPathComponent("activity.json") }

  func prepare() throws {
    let fm = FileManager.default
    for directory in [root, cache, screenshots, run] {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
  }

  /// Writes a private file (`0600`) inside a private parent directory (`0700`).
  static func writePrivate(_ data: Data, to file: URL) throws {
    let fm = FileManager.default
    let dir = file.deletingLastPathComponent()
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try data.write(to: file, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }
}

struct CallersConfig: Codable, Equatable {
  /// `open` admits every process running as you (default, agent-agnostic); `allowlist` admits only callers whose process chain matches `allow`.
  var mode = "open"
  var allow: [String] = []

  enum CodingKeys: String, CodingKey { case mode, allow }

  init() {}

  static func normalizeMode(_ raw: String) -> String? {
    let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return (lowered == "open" || lowered == "allowlist") ? lowered : nil
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let rawMode = try container.decodeIfPresent(String.self, forKey: .mode) {
      guard let normalized = CallersConfig.normalizeMode(rawMode) else {
        throw DecodingError.dataCorruptedError(forKey: .mode, in: container, debugDescription: "callers.mode must be \"open\" or \"allowlist\", got \"\(rawMode)\".")
      }
      mode = normalized
    }
    allow = try container.decodeIfPresent([String].self, forKey: .allow) ?? allow
  }
}

struct AppsConfig: Codable, Equatable {
  /// Bundle identifiers FreeSky refuses to observe or operate. A trailing `*` matches a prefix.
  var deny = AppConfig.defaultDeny
  /// When non-empty, only these apps may be used.
  var allow: [String] = []
  /// Per-app interactive approval mode: `"none"` (default) or `"prompt"`.
  var approval = "none"
  /// Apps permanently approved via interactive prompts (kept separate from `allow` so approvals do not restrict other apps).
  var approved: [String] = []

  enum CodingKeys: String, CodingKey { case deny, allow, approval, approved }

  init() {}

  static func normalizeApproval(_ raw: String) -> String? {
    let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return (lowered == "none" || lowered == "prompt") ? lowered : nil
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    deny = try container.decodeIfPresent([String].self, forKey: .deny) ?? deny
    allow = try container.decodeIfPresent([String].self, forKey: .allow) ?? allow
    if let rawApproval = try container.decodeIfPresent(String.self, forKey: .approval) {
      guard let normalized = AppsConfig.normalizeApproval(rawApproval) else {
        throw DecodingError.dataCorruptedError(
          forKey: .approval, in: container,
          debugDescription: "apps.approval must be \"none\" or \"prompt\", got \"\(rawApproval)\"."
        )
      }
      approval = normalized
    }
    approved = try container.decodeIfPresent([String].self, forKey: .approved) ?? approved
  }
}

struct LimitsConfig: Codable, Equatable {
  var maxNodes = 6000
  var maxChildren = 400
  var maxDepth = 48
  var maxLines = 800
  var maxChars = 40000
  var screenshotMaxEdge = 1280
  var screenshotScale = 1.0

  enum CodingKeys: String, CodingKey { case maxNodes, maxChildren, maxDepth, maxLines, maxChars, screenshotMaxEdge, screenshotScale }

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    maxNodes = max(1, min(100_000, try container.decodeIfPresent(Int.self, forKey: .maxNodes) ?? maxNodes))
    maxChildren = max(1, min(10_000, try container.decodeIfPresent(Int.self, forKey: .maxChildren) ?? maxChildren))
    maxDepth = max(1, min(256, try container.decodeIfPresent(Int.self, forKey: .maxDepth) ?? maxDepth))
    maxLines = max(1, min(20_000, try container.decodeIfPresent(Int.self, forKey: .maxLines) ?? maxLines))
    maxChars = max(256, min(2_000_000, try container.decodeIfPresent(Int.self, forKey: .maxChars) ?? maxChars))
    screenshotMaxEdge = max(64, min(8192, try container.decodeIfPresent(Int.self, forKey: .screenshotMaxEdge) ?? screenshotMaxEdge))
    let rawScale = try container.decodeIfPresent(Double.self, forKey: .screenshotScale) ?? screenshotScale
    screenshotScale = rawScale.isFinite ? max(0.1, min(4.0, rawScale)) : 1.0
  }
}

struct InputConfig: Codable, Equatable {
  /// Allow an action to bring the app to the front when background delivery is not enough.
  var foregroundFallback = false
  /// Automatically submit search fields (`AXSearchField`) after `set_value` unless overridden.
  var autosubmitSearchFields = true
  /// Automatically scroll offscreen elements into view before pointer actions.
  var autoScrollToVisible = true
  /// Wait briefly for UI mutations / busy indicators to settle after actions when requested.
  var waitForSettle = true

  enum CodingKeys: String, CodingKey {
    case foregroundFallback, autosubmitSearchFields, autoScrollToVisible, waitForSettle
  }

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    foregroundFallback = try container.decodeIfPresent(Bool.self, forKey: .foregroundFallback) ?? foregroundFallback
    autosubmitSearchFields = try container.decodeIfPresent(Bool.self, forKey: .autosubmitSearchFields) ?? autosubmitSearchFields
    autoScrollToVisible = try container.decodeIfPresent(Bool.self, forKey: .autoScrollToVisible) ?? autoScrollToVisible
    waitForSettle = try container.decodeIfPresent(Bool.self, forKey: .waitForSettle) ?? waitForSettle
  }
}

struct UiConfig: Codable, Equatable {
  var visualIndicator = true
  var escToAbort = true
  var detectUserIntervention = true

  enum CodingKeys: String, CodingKey { case visualIndicator, escToAbort, detectUserIntervention }

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    visualIndicator = try container.decodeIfPresent(Bool.self, forKey: .visualIndicator) ?? visualIndicator
    escToAbort = try container.decodeIfPresent(Bool.self, forKey: .escToAbort) ?? escToAbort
    detectUserIntervention = try container.decodeIfPresent(Bool.self, forKey: .detectUserIntervention) ?? detectUserIntervention
  }
}

struct ActivityState: Codable {
  var active: Bool
  var appName: String?
  var bundleId: String?
  var pid: Int32?
  var action: String?
  var updatedAt: Double

  init(
    active: Bool,
    appName: String? = nil,
    bundleId: String? = nil,
    pid: Int32? = nil,
    action: String? = nil,
    updatedAt: Double = Date().timeIntervalSince1970
  ) {
    self.active = active
    self.appName = appName
    self.bundleId = bundleId
    self.pid = pid
    self.action = action
    self.updatedAt = updatedAt
  }

  static func write(_ state: ActivityState, to url: URL) {
    guard let data = try? JSONEncoder().encode(state) else { return }
    try? Paths.writePrivate(data, to: url)
  }

  static func read(from url: URL) -> ActivityState? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(ActivityState.self, from: data)
  }

  static func clear(at url: URL) {
    try? FileManager.default.removeItem(at: url)
  }
}

struct AppConfig: Codable, Equatable {
  var callers = CallersConfig()
  var apps = AppsConfig()
  var limits = LimitsConfig()
  var input = InputConfig()
  var ui = UiConfig()

  /// The login window, SecurityAgent and password managers are never valid targets.
  static let defaultDeny = [
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.ScreenSaver.engine",
    "com.apple.LocalAuthentication.UIAgent",
    "com.apple.KeychainAccess", "com.apple.Passwords", "com.apple.Authenticator",
    freeskyBundleIdentifier,
    "com.1password.*", "com.agilebits.*", "com.protonmail.*", "com.bitwarden.*",
  ]

  enum CodingKeys: String, CodingKey { case callers, apps, limits, input, ui }

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    callers = try container.decodeIfPresent(CallersConfig.self, forKey: .callers) ?? callers
    apps = try container.decodeIfPresent(AppsConfig.self, forKey: .apps) ?? apps
    limits = try container.decodeIfPresent(LimitsConfig.self, forKey: .limits) ?? limits
    input = try container.decodeIfPresent(InputConfig.self, forKey: .input) ?? input
    ui = try container.decodeIfPresent(UiConfig.self, forKey: .ui) ?? ui
  }

  /// Loads the config, writing the defaults the first time so the file can be edited.
  static func load(_ paths: Paths) throws -> AppConfig {
    let file = paths.configFile
    guard FileManager.default.fileExists(atPath: file.path) else {
      let config = AppConfig()
      if nonEmpty(ProcessInfo.processInfo.environment["FREESKY_CONFIG"]) == nil {
        try paths.prepare()
        try write(config, to: file)
      }
      return config
    }
    do {
      return try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: file))
    } catch {
      throw FreeSkyError(
        "configurationInvalid",
        "FreeSky's config file is not valid: \(file.path). Fix or delete it; FreeSky recreates the defaults.",
        details: ["path": file.path, "error": "\(error)"]
      )
    }
  }

  /// Do not overwrite an unreadable file with defaults or a stale copy.
  @discardableResult
  static func update(_ paths: Paths, _ change: (inout AppConfig) -> Void) throws -> AppConfig {
    var config = try load(paths)
    change(&config)
    try write(config, to: paths.configFile)
    return config
  }

  static func write(_ config: AppConfig, to file: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try Paths.writePrivate(encoder.encode(config), to: file)
  }
}

/// Bundle identifiers match exactly, case-insensitively; a trailing `*` matches any suffix.
enum Match {
  static func bundle(_ entry: String, _ values: [String?]) -> Bool {
    let pattern = entry.trimmingCharacters(in: .whitespaces).lowercased()
    guard !pattern.isEmpty else { return false }
    return values.compactMap { $0 }.contains { value in
      let candidate = value.lowercased()
      if pattern.hasSuffix("*") { return candidate.hasPrefix(String(pattern.dropLast())) }
      return candidate == pattern
    }
  }
}
