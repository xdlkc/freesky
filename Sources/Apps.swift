import AppKit
import ApplicationServices
import CoreGraphics

struct AppInfo {
  let id: String
  let name: String
  let displayName: String
  let bundleIdentifier: String
  let path: String
  let pid: Int?
  let isRunning: Bool

  var json: [String: Any] {
    var result: [String: Any] = [
      "id": id,
      "name": name,
      "display_name": displayName,
      "bundle_identifier": bundleIdentifier,
      "path": path,
      "is_running": isRunning,
    ]
    if let pid { result["pid"] = pid }
    return result
  }
}

struct WindowTarget {
  let id: UInt32
  let title: String?
  let frame: CGRect
  let onScreen: Bool
  /// The accessibility root of this window; nil when no AX window matches it.
  let element: AXUIElement?

  var json: [String: Any] {
    ["id": Int(id), "title": title ?? "", "frame": rectJson(frame), "on_screen": onScreen]
  }
}

/// Finds applications and their windows and decides which window an observation uses.
@MainActor
enum Apps {
  struct AxWindow {
    let element: AXUIElement
    let windowId: CGWindowID?
    let frame: CGRect?
    let title: String?
    let isMain: Bool
    let isFocused: Bool
  }

  struct CGWindow {
    let id: UInt32
    let title: String?
    let frame: CGRect
    let onScreen: Bool
  }

  struct InstalledApp {
    let url: URL
    let names: Set<String>
    let identifier: String?
    let displayName: String
  }

  static func isLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
  }

  /// Apps this process opened, by the names they are asked for. The workspace's list of running
  /// apps hears of a new app a moment after it starts; until then it is known here first-hand.
  private static var opened: [String: NSRunningApplication] = [:]

  /// Whether a process with this id exists: an app that just quit is still listed for a moment.
  private static func alive(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    return kill(pid, 0) == 0 || errno != ESRCH
  }

  static func running() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter {
      !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && alive($0.processIdentifier)
    }
  }

  /// Resolves a display name, bundle identifier, app path or executable path.
  /// `beforeLaunch` runs between finding the app and opening it, so a policy can refuse it unseen.
  static func resolve(_ query: String, launch: Bool, beforeLaunch: (URL) throws -> Void = { _ in }) async throws -> (app: NSRunningApplication, launched: Bool) {
    let needle = (query as NSString).expandingTildeInPath
    guard !needle.isEmpty else {
      throw FreeSkyError("invalidArgument", "app is required: pass a display name, bundle identifier or app path from list_apps.")
    }
    if let app = runningApp(needle) { return (app, false) }
    guard launch else {
      throw FreeSkyError(
        "invalidApp",
        "'\(query)' is not running. get_app_state opens apps by default; for other actions call get_app_state first or pass launch: true.",
        details: ["app": query, "reason": "not_running"]
      )
    }
    let url = try appURL(needle)
    try beforeLaunch(url)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.addsToRecentItems = false
    do {
      let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
      opened[needle.lowercased()] = app
      if let identifier = app.bundleIdentifier { opened[identifier.lowercased()] = app }
      return (app, true)
    } catch {
      throw FreeSkyError("invalidApp", "Could not open '\(url.path)': \(error.localizedDescription)", details: ["app": query, "reason": "launch_failed"])
    }
  }

  /// How long an app is asked again when it does not answer a window read in time. One that was
  /// just opened is given time for its window to appear and for its accessibility tree; one that
  /// has been running gets a shorter grace period before it is reported as not answering.
  nonisolated static let launchPatience: TimeInterval = 8
  nonisolated static let busyPatience: TimeInterval = 2

  /// Apps that build their accessibility tree only when an assistive technology asks for it are
  /// asked with both attributes: Chromium and Electron apps answer `AXManualAccessibility`,
  /// while native / Office / Spotify / VoiceOver-gated apps answer `AXEnhancedUserInterface`.
  private static let wakeUps = ["AXManualAccessibility", "AXEnhancedUserInterface"]

  /// Bundle IDs (exact or prefix) known to expose empty or incomplete AX trees until
  /// `AXManualAccessibility` and `AXEnhancedUserInterface` are explicitly enabled.
  private static let proactiveAxEnableBundleIDs: Set<String> = [
    "com.spotify.client",
    "com.microsoft.excel",
    "com.microsoft.word",
    "com.microsoft.powerpoint",
    "company.thebrowser.browser",
    "company.thebrowser.dia",
    "com.openai.atlas",
    "com.openai.atlas.beta",
    "com.google.chrome",
    "com.google.chrome.canary",
    "com.google.chrome.beta",
    "com.brave.browser",
    "com.microsoft.edgemac",
    "org.chromium.chromium",
    "com.vivaldi.vivaldi",
    "com.operasoftware.opera",
    "com.microsoft.vscode",
    "com.microsoft.vscodeinsiders",
    "com.tinyspeck.slackmacgap",
    "notion.id",
    "com.hnc.discord",
    "com.figma.desktop",
    "md.obsidian",
    "com.linear",
  ]

  private static let proactiveAxEnablePrefixes = [
    "com.electron.",
    "com.google.chrome.",
    "com.openai.atlas.",
    "com.todesktop.",
  ]

  /// PIDs for which proactive AX enablement has already been applied in this process.
  private static var proactivelyEnabledPids: Set<pid_t> = []

  private static func needsProactiveAxEnablement(_ pid: pid_t) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
    let bundleId = (app.bundleIdentifier ?? "").lowercased()
    if proactiveAxEnableBundleIDs.contains(bundleId) { return true }
    if proactiveAxEnablePrefixes.contains(where: { bundleId.hasPrefix($0) }) { return true }
    if let bundleURL = app.bundleURL {
      let electronFramework = bundleURL
        .appendingPathComponent("Contents/Frameworks/Electron Framework.framework", isDirectory: true)
      if FileManager.default.fileExists(atPath: electronFramework.path) { return true }
    }
    return false
  }

  /// Sets both `AXManualAccessibility` and `AXEnhancedUserInterface` on `appElement`, returning
  /// the attributes that succeeded.
  @discardableResult
  private static func enableAccessibilityAttributes(for pid: pid_t, tried: inout Set<String>) -> [String] {
    let appElement = Ax.application(pid)
    var succeeded: [String] = []
    for attribute in wakeUps where !tried.contains(attribute) {
      tried.insert(attribute)
      if AXUIElementSetAttributeValue(appElement, attribute as CFString, kCFBooleanTrue) == .success {
        succeeded.append(attribute)
      }
    }
    return succeeded
  }

  /// What was found when an app's windows were read, for when none of them could be used.
  struct Reading {
    /// The AXError the window list ended with, when the list itself could not be read.
    var listError: Int?
    /// The windows the app exposed through accessibility.
    var exposed: [AxWindow]
    /// The attributes that were set to ask the app for its tree.
    var asked: [String]
    /// Windows the window server knows, none of which exposes a tree.
    var onScreen: Int
    /// Whether FreeSky launched the app on this call.
    var launched: Bool = false

    /// What to tell the caller: what the app answered, and what to do about it.
    func warning(waited: TimeInterval) -> [String: Any] {
      let tried = asked.isEmpty ? "" : " FreeSky asked it for a tree with \(asked.joined(separator: " and ")), without effect."
      let wait = launched && waited >= 1.0 ? "FreeSky opened it \(Int(waited.rounded(.up))) s ago and waited for it. " : ""
      let message: String
      if let listError {
        message = "The app is running but does not answer accessibility reads: its windows could not be read (AXError \(listError)). "
          + "\(wait)Some apps expose nothing while they are in the background.\(tried) "
          + "Call get_app_state again; if it still does not answer, pass foreground true to bring it to the front first."
      } else {
        message = "The app has \(onScreen) window\(onScreen == 1 ? "" : "s") in the window server but exposes \(exposed.count) through accessibility, "
          + "and none of them matches a window in the window server.\(tried) "
          + "Call get_app_state again with window_id set to another window from windows, or pass foreground true to bring the app to the front first."
      }
      var warning: [String: Any] = ["code": "accessibilityError", "message": message]
      if let listError { warning["ax_error"] = listError }
      if !asked.isEmpty { warning["asked_for_tree_with"] = asked }
      return warning
    }
  }

  struct Selection {
    /// The window to observe; nil when no window exposes an accessibility tree.
    let target: WindowTarget?
    let all: [WindowTarget]
    /// Why nothing could be observed, when `target` is nil.
    let reading: Reading?

    /// The window's accessibility root, or nil.
    var root: AXUIElement? { target?.element }
  }

  /// Windows in front-to-back order, each tied to its accessibility root when one matches.
  static func windows(pid: pid_t) async throws -> [WindowTarget] {
    let deadline = Date().addingTimeInterval(busyPatience)
    while true {
      let read = targets(pid: pid)
      if let error = read.listError {
        guard error.timedOut, Date() < deadline else { throw error }
        try? await Task.sleep(nanoseconds: 250_000_000)
        continue
      }
      return read.all
    }
  }

  /// The window to observe: the one named by `id`, else the app's main window. An app FreeSky has
  /// just opened is given time to show a window and its tree; an app that was already running is
  /// asked again only while it does not answer in time. When no window exposes a tree, the
  /// selection says so with what the app answered, instead of failing without a reason.
  static func selectWindow(pid: pid_t, prefer id: UInt32?, launched: Bool) async throws -> Selection {
    let started = Date()
    let deadline = started.addingTimeInterval(launched ? launchPatience : busyPatience)
    var tried = Set<String>()
    var asked: [String] = []

    // Proactively enable AX trees for Electron, Chromium, Spotify, Excel, Arc, Dia, etc.
    proactivelyEnabledPids = proactivelyEnabledPids.filter { alive($0) }
    if !proactivelyEnabledPids.contains(pid), needsProactiveAxEnablement(pid) {
      proactivelyEnabledPids.insert(pid)
      let enabled = enableAccessibilityAttributes(for: pid, tried: &tried)
      asked.append(contentsOf: enabled)
      if !enabled.isEmpty {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
    }

    while true {
      let read = targets(pid: pid)
      if let error = read.listError, error.timedOut, Date() < deadline {
        try? await Task.sleep(nanoseconds: 250_000_000)
        continue
      }
      if read.all.isEmpty, launched, Date() < deadline {
        try? await Task.sleep(nanoseconds: 200_000_000)
        continue
      }
      if let target = try pick(read.all, read.ax ?? [], prefer: id) {
        return Selection(target: target, all: read.all, reading: nil)
      }
      guard Date() < deadline else {
        return Selection(target: nil, all: read.all, reading: Reading(
          listError: read.listError?.details?["ax_error"] as? Int, exposed: read.ax ?? [], asked: asked,
          onScreen: read.all.count, launched: launched
        ))
      }
      // Nothing exposes a tree yet. Try both wake-up attributes cleanly once.
      let newlyAsked = enableAccessibilityAttributes(for: pid, tried: &tried)
      asked.append(contentsOf: newlyAsked)
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
  }

  /// The window to observe among those read: the one named by `id`, else the app's main or focused
  /// window. Nil when the chosen window exposes no accessibility tree.
  private static func pick(_ all: [WindowTarget], _ ax: [AxWindow], prefer id: UInt32?) throws -> WindowTarget? {
    if let id {
      guard let target = all.first(where: { $0.id == id }) else {
        throw FreeSkyError("windowNotFound", "Window \(id) is gone; call get_app_state again to see the current windows.")
      }
      return target.element == nil ? nil : target
    }
    guard !all.isEmpty else {
      throw FreeSkyError("noWindow", "The app is running but has no window to observe. Open a window in the app, then call get_app_state again.")
    }
    if let preferred = ax.first(where: { $0.isMain }) ?? ax.first(where: { $0.isFocused }),
       let target = all.first(where: { target in target.element.map { CFEqual($0, preferred.element) } == true })
    {
      return target
    }
    return all.first { $0.onScreen && $0.element != nil } ?? all.first { $0.element != nil }
  }

  /// Both window sources of an app, matched to each other. `listError` is set when the app's
  /// window list could not be read at all; its windows are then known from the window server only.
  private static func targets(pid: pid_t) -> (all: [WindowTarget], ax: [AxWindow]?, listError: FreeSkyError?) {
    let ax: [AxWindow]
    let listError: FreeSkyError?
    do { ax = try axWindows(pid: pid); listError = nil } catch { ax = []; listError = error as? FreeSkyError }
    let cg = cgWindows(pid)
    var matchedAx = [Int?](repeating: nil, count: cg.count)
    var used = Set<Int>()

    // Pass 1: exact CGWindowID match via `_AXUIElementGetWindow`.
    for (ci, window) in cg.enumerated() {
      if let ai = ax.indices.first(where: { !used.contains($0) && ax[$0].windowId == window.id }) {
        matchedAx[ci] = ai
        used.insert(ai)
      }
    }
    // Pass 2: frame match for AX windows whose window ID could not be read.
    for (ci, window) in cg.enumerated() where matchedAx[ci] == nil {
      if let ai = ax.indices.first(where: { index in
        guard !used.contains(index), let frame = ax[index].frame else { return false }
        return abs(frame.minX - window.frame.minX) < 2 && abs(frame.minY - window.frame.minY) < 2
          && abs(frame.width - window.frame.width) < 2 && abs(frame.height - window.frame.height) < 2
      }) {
        matchedAx[ci] = ai
        used.insert(ai)
      }
    }
    // Pass 3: title match for a window that moved between the two reads.
    for (ci, window) in cg.enumerated() where matchedAx[ci] == nil {
      guard let title = nonEmpty(window.title) else { continue }
      if let ai = ax.indices.first(where: { !used.contains($0) && nonEmpty(ax[$0].title) == title }) {
        matchedAx[ci] = ai
        used.insert(ai)
      }
    }

    let all = cg.enumerated().map { ci, window -> WindowTarget in
      let match = matchedAx[ci].map { ax[$0] }
      return WindowTarget(
        id: window.id, title: nonEmpty(window.title) ?? match?.title,
        frame: window.frame, onScreen: window.onScreen, element: match?.element
      )
    }
    return (all, listError == nil ? ax : nil, listError)
  }

  /// Whether accessibility reads work at all here, read off an app that is running: macOS can
  /// report a grant while apps do not answer.
  static func readability() -> [String: Any] {
    guard AXIsProcessTrusted() else { return ["readable": false, "why": "Accessibility is not granted to this process."] }
    let apps = running().filter { $0.activationPolicy == .regular }
    guard !apps.isEmpty else {
      return ["readable": false, "why": "No app with windows is running to read."]
    }
    // Prefer an app that actually has at least one window (Finder first if it has windows),
    // so zero open Finder windows never produces a false-negative accessibility failure.
    let ordered = apps.sorted { lhs, rhs in
      (lhs.bundleIdentifier == "com.apple.finder" ? 0 : 1) < (rhs.bundleIdentifier == "com.apple.finder" ? 0 : 1)
    }
    let probe = ordered.first(where: { !cgWindows($0.processIdentifier).isEmpty }) ?? ordered[0]
    let read = targets(pid: probe.processIdentifier)
    var report: [String: Any] = ["probe": probe.bundleIdentifier ?? "pid-\(probe.processIdentifier)", "windows": read.all.count]
    if let error = read.listError {
      report["readable"] = false
      report["why"] = "Its window list could not be read (AXError \(error.details?["ax_error"] ?? "?"))."
    } else if read.all.contains(where: { $0.element != nil }) {
      report["readable"] = true
    } else if read.all.isEmpty {
      // No regular app had open windows; AXWindows succeeded with an empty list, or verify AXMenuBar.
      let menuBar = Ax.copyAttribute(Ax.application(probe.processIdentifier), "AXMenuBar")
      if menuBar.error == .success && menuBar.value != nil {
        report["readable"] = true
      } else {
        report["readable"] = true
        report["note"] = "No regular app had an open window; AXWindows succeeded with 0 windows."
      }
    } else {
      report["readable"] = false
      report["why"] = "It exposes \(read.ax?.count ?? 0) of them through accessibility."
    }
    return report
  }

  static func listInfos(includeInstalled: Bool) -> [AppInfo] {
    var output: [AppInfo] = []
    var seen = Set<String>()
    let runningApps = running()
      .filter { $0.activationPolicy == .regular }
      .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    for app in runningApps {
      let identifier = app.bundleIdentifier ?? "pid-\(app.processIdentifier)"
      seen.insert(identifier.lowercased())
      let shown = nonEmpty(app.localizedName) ?? app.bundleURL.map(displayName(ofBundle:)) ?? identifier
      output.append(AppInfo(
        id: identifier,
        name: shown,
        displayName: shown,
        bundleIdentifier: app.bundleIdentifier ?? "",
        path: app.bundleURL?.path ?? app.executableURL?.path ?? "",
        pid: Int(app.processIdentifier),
        isRunning: true
      ))
    }
    guard includeInstalled else { return output }
    let installed = installedApps().sorted {
      $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
    }
    for app in installed {
      guard let identifier = app.identifier else { continue }
      let key = identifier.lowercased()
      guard !seen.contains(key) else { continue }
      seen.insert(key)
      output.append(AppInfo(
        id: identifier,
        name: app.displayName,
        displayName: app.displayName,
        bundleIdentifier: identifier,
        path: app.url.path,
        pid: nil,
        isRunning: false
      ))
    }
    return output
  }

  static func list(includeInstalled: Bool) -> [[String: Any]] {
    listInfos(includeInstalled: includeInstalled).map(\.json)
  }

  private static func runningApp(_ needle: String) -> NSRunningApplication? {
    let lowered = needle.lowercased()
    // Prefer regular GUI apps over background/accessory helpers that share a name or bundle.
    let apps = running().sorted {
      ($0.activationPolicy == .regular ? 0 : 1) < ($1.activationPolicy == .regular ? 0 : 1)
    }
    let isPath = needle.hasPrefix("/") || needle.contains("/")
    let wanted = isPath ? URL(fileURLWithPath: needle).resolvingSymlinksInPath().path.lowercased() : ""
    opened = opened.filter { !$0.value.isTerminated && alive($0.value.processIdentifier) }
    return apps.first { ($0.bundleIdentifier ?? "").lowercased() == lowered }
      ?? apps.first { names(of: $0).contains(lowered) }
      ?? apps.first { app in
        [app.bundleURL?.path, app.executableURL?.path].compactMap { $0 }.contains { path in
          path.lowercased() == lowered || (isPath && URL(fileURLWithPath: path).resolvingSymlinksInPath().path.lowercased() == wanted)
        }
      }
      ?? opened[lowered]
  }

  /// Every name a running app answers to, lowercased.
  nonisolated static func names(of app: NSRunningApplication) -> Set<String> {
    var names = names(ofBundle: app.bundleURL)
    if let shown = nonEmpty(app.localizedName) { names.insert(shown.lowercased()) }
    return names
  }

  /// The names in an app bundle, lowercased: its file name and the display and bundle names from
  /// Info.plist, in the system's language and as written. A system that shows "系统设置" still
  /// carries "System Settings", and either finds the app.
  nonisolated static func names(ofBundle url: URL?) -> Set<String> {
    guard let url else { return [] }
    return names(ofBundle: url, bundle: url.pathExtension == "app" ? Bundle(url: url) : nil)
  }

  nonisolated private static func names(ofBundle url: URL, bundle: Bundle?) -> Set<String> {
    var found: [String?] = [url.deletingPathExtension().lastPathComponent]
    for key in ["CFBundleDisplayName", "CFBundleName"] {
      found.append(bundle?.object(forInfoDictionaryKey: key) as? String)
      found.append(bundle?.infoDictionary?[key] as? String)
    }
    return Set(found.compactMap { nonEmpty($0?.trimmingCharacters(in: .whitespaces)) }.map { $0.lowercased() })
  }

  /// What an installed app is called in the system's language, or its file name.
  nonisolated static func displayName(ofBundle url: URL) -> String {
    displayName(ofBundle: url, bundle: Bundle(url: url))
  }

  nonisolated private static func displayName(ofBundle url: URL, bundle: Bundle?) -> String {
    for key in ["CFBundleDisplayName", "CFBundleName"] {
      if let name = bundle?.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
    }
    return url.deletingPathExtension().lastPathComponent
  }

  private static func appURL(_ needle: String) throws -> URL {
    if needle.hasPrefix("/") {
      var url = URL(fileURLWithPath: needle)
      while url.pathExtension != "app", url.path != "/" { url = url.deletingLastPathComponent() }
      if url.pathExtension == "app", FileManager.default.fileExists(atPath: url.path) { return url }
      throw FreeSkyError("invalidApp", "'\(needle)' is not an installed app.")
    }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: needle) { return url }
    if let app = installedApps().first(where: { $0.names.contains(needle.lowercased()) }) { return app.url }
    throw FreeSkyError(
      "invalidApp",
      "No app named '\(needle)' was found. Use a display name, bundle identifier or app path; list_apps shows what is installed.",
      details: ["app": needle]
    )
  }

  private static func installedApps() -> [InstalledApp] {
    let directories = [
      "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
      "~/Applications", "/System/Library/CoreServices",
    ].map { ($0 as NSString).expandingTildeInPath }
    var result: [InstalledApp] = []
    for directory in directories {
      guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
      for entry in entries where entry.hasSuffix(".app") {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(entry, isDirectory: true)
        let bundle = Bundle(url: url)
        var names = names(ofBundle: url, bundle: bundle)
        if let identifier = bundle?.bundleIdentifier { names.insert(identifier.lowercased()) }
        result.append(InstalledApp(url: url, names: names, identifier: bundle?.bundleIdentifier, displayName: displayName(ofBundle: url, bundle: bundle)))
      }
    }
    return result
  }

  static func cgWindows(_ pid: pid_t) -> [CGWindow] {
    guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { info in
      guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
        (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
        let frame = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
        frame.width >= 40, frame.height >= 40,
        (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01,
        let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
      else { return nil }
      return CGWindow(
        id: id,
        title: info[kCGWindowName as String] as? String,
        frame: frame,
        onScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
      )
    }
  }

  private static var rtldDefault: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: -2) }

  private typealias MainConnectionIDFn = @convention(c) () -> UInt32
  private typealias CopyAssociatedWindowsFn = @convention(c) (UInt32, CGWindowID) -> Unmanaged<CFArray>?

  private static let mainConnectionID: MainConnectionIDFn? = (
    dlsym(rtldDefault, "SLSMainConnectionID") ?? dlsym(rtldDefault, "CGSMainConnectionID")
  ).map { unsafeBitCast($0, to: MainConnectionIDFn.self) }

  private static let copyAssociatedWindows: CopyAssociatedWindowsFn? = (
    dlsym(rtldDefault, "SLSCopyAssociatedWindows") ?? dlsym(rtldDefault, "CGSCopyAssociatedWindows")
  ).map { unsafeBitCast($0, to: CopyAssociatedWindowsFn.self) }

  /// Queries SkyLight (`SLSCopyAssociatedWindows` / `CGSCopyAssociatedWindows`) for window IDs
  /// associated with `primaryWindowId` (such as attached sheets, popovers, and cross-process
  /// open/save panels). Returns an empty set safely if the private symbol is unavailable.
  private static func associatedWindowIDs(for primaryWindowId: CGWindowID) -> Set<CGWindowID> {
    guard let mainConnectionID, let copyAssociatedWindows else { return [] }
    let cid = mainConnectionID()
    guard cid != 0,
          let array = copyAssociatedWindows(cid, primaryWindowId)?.takeRetainedValue() as? [NSNumber]
    else { return [] }
    return Set(array.map(\.uint32Value))
  }

  /// Additional on-screen windows associated with `primaryWindowId` (including cross-process
  /// sheets/popovers/menus via SkyLight) or owned by `pid` with `layer > 0` that intersect or lie
  /// within 40pt of `primaryFrame`, returned in back-to-front z-order for painter's-order
  /// compositing onto the primary window screenshot.
  static func additionalWindowIDs(for pid: pid_t, primaryWindowId: Int, primaryFrame: Rect) -> [(id: Int, frame: Rect)] {
    let list = onScreenList()
    guard !list.isEmpty else { return [] }
    let selfPid = getpid()
    let expanded = primaryFrame.cgRect.insetBy(dx: -40, dy: -40)
    let associated: Set<CGWindowID> = UInt32(exactly: primaryWindowId).map { associatedWindowIDs(for: $0) } ?? []
    let primaryIndex = list.firstIndex { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == primaryWindowId } ?? list.count

    var frontToBack: [(id: Int, frame: Rect)] = []
    var seen = Set<Int>()
    for (idx, info) in list.enumerated() {
      guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
            id != primaryWindowId,
            !seen.contains(id),
            let ownerPid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            ownerPid != selfPid,
            (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.width >= 10, bounds.height >= 10,
            bounds.intersects(expanded)
      else { continue }
      let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
      let isSamePidOverlay = (ownerPid == pid && layer > 0)
      let isAssociated = UInt32(exactly: id).map { associated.contains($0) } == true
        && (layer > 0 || ownerPid != pid || idx < primaryIndex)
      guard isSamePidOverlay || isAssociated else { continue }
      seen.insert(id)
      frontToBack.append((id: id, frame: Rect(bounds)))
    }
    return frontToBack.reversed()
  }

  static func additionalWindowIDs(for pid: pid_t, primaryWindowId: UInt32, primaryFrame: CGRect) -> [(id: Int, frame: Rect)] {
    additionalWindowIDs(for: pid, primaryWindowId: Int(primaryWindowId), primaryFrame: Rect(primaryFrame))
  }

  /// The level of the Dock's windows. The Dock keeps a window the size of the screen at this level
  /// that takes no click (measured on macOS 27), so it is not listened to when nothing else says who
  /// owns a point.
  nonisolated private static let dockLevel = 20

  /// The app a pointer event at `point` would land in. Accessibility names the frontmost thing there
  /// that takes a click; where it names nothing, the frontmost window drawn there below the Dock's
  /// level does. FreeSky's own overlay windows are always skipped. Nil where neither finds a window:
  /// the desktop, or somewhere off screen.
  nonisolated static func ownerOfHit(at point: CGPoint) -> pid_t? {
    let selfPid = getpid()
    if let element = Ax.element(at: point) {
      var owner: pid_t = 0
      if AXUIElementGetPid(element, &owner) == .success, owner != selfPid { return owner }
    }
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for info in list {
      guard let ownerPid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            ownerPid != selfPid,
            (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 < dockLevel,
            (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.contains(point)
      else { continue }
      return ownerPid
    }
    return nil
  }

  /// Whether the app with `pid` has a window on screen at `point`.
  static func hasWindow(at point: CGPoint, pid: pid_t) -> Bool {
    cgWindows(pid).contains { $0.onScreen && $0.frame.contains(point) }
  }

  /// The windows the window server has on screen for the app with `pid`, front to back and at every
  /// level, menus and popovers included: Codex's `orderedWindows()`. A click at a point reaches the first
  /// of them whose frame lies there.
  static func shownWindows(pid: pid_t) -> [(id: UInt32, frame: CGRect)] {
    windows(pid: pid, options: [.optionOnScreenOnly, .excludeDesktopElements], visibleOnly: true)
  }

  /// Every window the window server lists for the process with `pid`, on screen or not.
  static func windows(pid: pid_t) -> [(id: UInt32, frame: CGRect)] {
    windows(pid: pid, options: [.optionAll], visibleOnly: false)
  }

  private static func windows(pid: pid_t, options: CGWindowListOption, visibleOnly: Bool) -> [(id: UInt32, frame: CGRect)] {
    let list = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
    return list.compactMap { info in
      guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
            (!visibleOnly || (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01),
            let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            let frame = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
      else { return nil }
      return (id, frame)
    }
  }

  /// The frame of the window with `id` as the window server lists it, on screen or not.
  static func windowFrame(_ id: UInt32) -> CGRect? {
    guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for info in list where (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id {
      return (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }
    return nil
  }

  private static func onScreenList() -> [[String: Any]] {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
  }

  /// WindowServer layer (`kCGWindowLayer`) of `windowId` from the on-screen window list,
  /// falling back to a direct window lookup and defaulting to `0` (normal window level).
  static func windowLayer(of windowId: UInt32) -> Int {
    for info in onScreenList() where (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowId {
      return (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
    }
    if let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
       let info = list.first
    {
      return (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
    }
    return 0
  }

  /// Whether `windowId` is currently present on the active Space (on-screen window list).
  static func isWindowOnActiveSpace(_ windowId: UInt32) -> Bool {
    onScreenList().contains { info in
      (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowId
    }
  }

  private static func ownerPid(of windowId: CGWindowID) -> pid_t? {
    guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
          let info = list.first
    else { return nil }
    return (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
  }

  /// The window a click at `point` (CoreGraphics global top-down coordinates) would land in,
  /// by the window server's own answer via AppKit's `NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`.
  /// AppKit global coordinates flip Y relative to the primary display's height, across all monitors.
  /// FreeSky's own overlay windows are skipped so click-through indicators never masquerade as covers.
  static func windowAt(point: CGPoint) -> CGWindowID? {
    let selfPid = getpid()
    if NSApp != nil {
      let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
      if primaryHeight > 0 {
        let appKitPoint = CGPoint(x: point.x, y: primaryHeight - point.y)
        var below = 0
        for _ in 0..<8 {
          let number = NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: below)
          if number <= 0 {
            if below == 0 { break }
            return nil
          }
          let windowId = UInt32(number)
          if ownerPid(of: windowId) == selfPid {
            below = number
            continue
          }
          return windowId
        }
      }
    }
    for info in onScreenList() {
      guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != selfPid,
            (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 < dockLevel,
            (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.contains(point)
      else { continue }
      return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    }
    return nil
  }

  static func axWindows(pid: pid_t) throws -> [AxWindow] {
    let result = Ax.copyAttribute(Ax.application(pid), "AXWindows")
    guard let windows = result.value as? [AXUIElement] else {
      throw FreeSkyError(
        "accessibilityError",
        "The app's windows cannot be read (AXError \(result.error.rawValue)); it may not be responding or may not expose an accessibility tree.",
        details: ["ax_error": Int(result.error.rawValue)]
      )
    }
    return windows.map { window in
      AXUIElementSetMessagingTimeout(window, 1.0)
      return AxWindow(
        element: window,
        windowId: Ax.windowNumber(of: window),
        frame: Ax.frame(window),
        title: Ax.copyAttribute(window, "AXTitle").value as? String,
        isMain: (Ax.copyAttribute(window, "AXMain").value as? NSNumber)?.boolValue ?? false,
        isFocused: (Ax.copyAttribute(window, "AXFocused").value as? NSNumber)?.boolValue ?? false
      )
    }
  }
}

/// An app can fail an accessibility read for many reasons; only one of them gets better by asking again.
extension FreeSkyError {
  /// Whether an accessibility read failed because the app did not answer in time (AXError -25204),
  /// as an app that is busy or was just opened does.
  var timedOut: Bool {
    guard code == "accessibilityError", let raw = details?["ax_error"] as? Int else { return false }
    return AXError(rawValue: Int32(raw)).map(Ax.timedOut) == true
  }
}

/// Which apps FreeSky may touch. The defaults protect the login window,
/// SecurityAgent and password managers; the config can change both lists.
enum AppPolicy {
  static func check(_ config: AppConfig, _ app: NSRunningApplication) throws {
    try check(config, label: app.localizedName, bundleIdentifier: app.bundleIdentifier, names: Apps.names(of: app), path: app.bundleURL?.path)
  }

  static func check(_ config: AppConfig, appAt url: URL) throws {
    try check(config, label: Apps.displayName(ofBundle: url), bundleIdentifier: Bundle(url: url)?.bundleIdentifier, names: Apps.names(ofBundle: url), path: url.path)
  }

  /// Entries are matched against the bundle identifier, every name of the app and the bundle path,
  /// so an entry written as "System Settings" also holds on a system that shows another name.
  private static func check(_ config: AppConfig, label shown: String?, bundleIdentifier: String?, names: Set<String>, path: String?) throws {
    let label = shown ?? bundleIdentifier ?? "pid"
    var values = [bundleIdentifier, path]
    values += names.map { $0 }
    if config.apps.deny.contains(where: { Match.bundle($0, values) }) {
      throw FreeSkyError(
        "appNotAllowed",
        "FreeSky is blocked from using the app '\(label)' by your configuration (apps.deny in the FreeSky config).",
        details: ["app": bundleIdentifier ?? label]
      )
    }
    if !config.apps.allow.isEmpty && !config.apps.allow.contains(where: { Match.bundle($0, values) }) {
      throw FreeSkyError(
        "appNotAllowed",
        "FreeSky is only allowed to use apps listed in your configuration (apps.allow); '\(label)' is not listed.",
        details: ["app": bundleIdentifier ?? label]
      )
    }
  }
}
