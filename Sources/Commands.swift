import AppKit
import ApplicationServices
import CoreGraphics

/// The operations behind both the command line and the MCP tools. Every
/// operation admits the caller, applies the app policy and checks permissions
/// before it touches an app.
@MainActor
enum Commands {
  private static func argument(_ message: String) -> FreeSkyError { FreeSkyError("invalidArgument", message) }

  /// The one place Accessibility is required. The readers below report only what they read.
  private static func requireAccessibility() throws {
    guard AXIsProcessTrusted() else { throw Remediation.denied(Permission.accessibility, launcher: Callers.launcher()?.name) }
  }

  /// `chain` is the ancestry the allowlist is checked against: the caller's own, or the
  /// client's when the command runs in the detached instance.
  static func authorize(_ config: AppConfig, chain: [ProcessFacts] = Callers.chain()) throws {
    if let denial = Callers.evaluate(config, chain: chain) { throw denial }
  }

  // MARK: Observe

  static func listApps(includeInstalled: Bool) -> [String: Any] {
    var result: [String: Any] = ["apps": Apps.list(includeInstalled: includeInstalled)]
    if !includeInstalled { result["hint"] = "Running apps only. Pass include_installed true to list every installed app." }
    return result
  }

  struct Attached {
    let app: NSRunningApplication
    let selection: Apps.Selection
    let launched: Bool
  }

  private static func attach(_ config: AppConfig, _ paths: Paths, _ query: String, launch: Bool, windowId: UInt32?, foreground: Bool) async throws -> Attached {
    if Apps.isLocked() { throw FreeSkyError("screenLocked", "The screen is locked. Unlock the Mac, then call again.") }
    // The policy runs on the bundle before it is opened, or on the running app: a refused app is never
    // launched. The permission is checked before an app is opened too, so opening it is left to the
    // process that can then read it: the detached instance, when this one lacks the grant.
    let (app, launched) = try await Apps.resolve(query, launch: launch, beforeLaunch: { url in
      try AppPolicy.check(config, appAt: url)
      try requireAccessibility()
      try AppApproval.check(bundleId: Bundle(url: url)?.bundleIdentifier, appName: Apps.displayName(ofBundle: url), config: config, paths: paths)
    })
    try AppPolicy.check(config, app)
    try requireAccessibility()
    try AppApproval.check(bundleId: app.bundleIdentifier, appName: app.localizedName ?? query, config: config, paths: paths)
    // Some apps expose no tree while they are in the background; the caller decides when a switch is worth it.
    if foreground, !(await Input.bringToFront(app)) {
      throw FreeSkyError(
        "foregroundUnavailable",
        "macOS did not bring '\(app.localizedName ?? query)' to the front, so the app was read in the background."
      )
    }
    let selection = try await Apps.selectWindow(pid: app.processIdentifier, prefer: windowId, launched: launched)
    return Attached(app: app, selection: selection, launched: launched)
  }

  private static var instructedApps: Set<String> = []

  private static let appSpecificInstructions: [String: String] = [
    "com.googlecode.iterm2":
      "iTerm2: Settings open in a separate window (check `windows` and pass `window_id`). For popup buttons (e.g., Presets), use `perform_secondary_action` with `AXShowMenu` or click the popup button, then call `get_app_state` to inspect the open menu items and click by `element_index` (or press Space to confirm a highlighted menu item in background mode).",
    "com.apple.Safari":
      "Safari: Use `press_key` (`super+l`) or `set_value` on the address/search bar to navigate (browser address/search fields auto-submit by default). Web page controls live inside `AXWebArea`; use `wait_for_settle: true` after navigation.",
    "com.google.Chrome":
      "Chrome: Use `press_key` (`super+l`) or `set_value` on the address bar to navigate (auto-submits by default). If web content elements are missing in the background, retry `get_app_state` with `foreground: true` or `wait_for_settle: true`.",
    "company.thebrowser.Browser":
      "Arc: Use `press_key` (`super+l` or `super+t`) to open the command bar for navigation. Sidebar tabs and Spaces live outside `AXWebArea`; call `get_app_state` after switching tabs.",
    "com.tinyspeck.slackmacgap":
      "Slack: Use `press_key` (`super+k`) for Quick Switcher to jump between channels and DMs. Prefer `paste` over `type_text` for multi-line messages (Return sends the message; Shift+Return inserts a newline).",
    "notion.id":
      "Notion: Use `press_key` (`super+p`) for Quick Find to jump to pages. Prefer `paste` (`format: \"md\"`) for structured or multi-line content; slash commands open an inline menu navigable with Up/Down and Return.",
    "com.apple.Music":
      "Apple Music: Use the sidebar to switch between Library, Search, and Playlists, and `set_value` on the search field to search (auto-submits). Track rows may require double-clicking (`click_count: 2`) or pressing Return to start playback.",
    "com.apple.iWork.Numbers":
      "Numbers: Click a cell once to select it, then `type_text` or press Return to enter edit mode; press Tab or Return to commit and move to the next cell. Use the Format/Organize inspector tabs for styling and formulas.",
    "com.apple.clock":
      "Clock: Switch between World Clock, Alarms, Stopwatch, and Timer via the top toolbar tabs. For alarms and timers, set hour/minute fields directly or use the stepper buttons.",
    "com.spotify.client":
      "Spotify: Use `press_key` (`super+k` or `super+l`) to focus Search. If the accessibility tree is sparse in the background, retry `get_app_state` with `foreground: true`; playback controls live in the bottom Now Playing bar.",
  ]

  /// Observes a window. When the app exposes no accessibility tree, the result still says what is
  /// known (the app, its windows, what accessibility answered) with a warning, so the next step
  /// is visible instead of a bare failure.
  static func state(
    _ config: AppConfig, _ paths: Paths, app query: String, windowId: UInt32?, screenshot: Bool, launch: Bool, foreground: Bool,
    disableDiff: Bool = true, waitForSettle: Bool = false
  ) async throws -> [String: Any] {
    let started = Date()
    let attached = try await attach(config, paths, query, launch: launch, windowId: windowId, foreground: foreground)
    // Observing the app clears any prior user-intervention lock so the agent can resume cleanly.
    SessionGuard.shared.clearIntervention(for: attached.app.processIdentifier)
    let all = attached.selection.all
    var result: [String: Any] = [
      "app": attached.app.bundleIdentifier ?? query,
      "app_name": attached.app.localizedName ?? query,
      "pid": Int(attached.app.processIdentifier),
      "windows": all.map(\.json),
      "launched": attached.launched,
    ]
    if let bundleId = attached.app.bundleIdentifier,
      !instructedApps.contains(bundleId),
      let instructions = appSpecificInstructions[bundleId]
    {
      instructedApps.insert(bundleId)
      result["app_instructions"] = instructions
    }
    guard let target = attached.selection.target, let root = target.element else {
      result["window"] = NSNull()
      result["text"] = ""
      result["diff"] = false
      result["element_count"] = 0
      result["truncated"] = false
      result["omitted_elements"] = 0
      result["warnings"] = [attached.selection.reading?.warning(waited: Date().timeIntervalSince(started)) ?? ["code": "accessibilityError"]]
      result["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
      return result
    }
    if waitForSettle && config.input.waitForSettle {
      await Ax.waitForSettle(pid: attached.app.processIdentifier, root: root)
    }
    let store = SnapshotStore(directory: paths.cache)
    let previousSnapshot = store.load(bundleId: attached.app.bundleIdentifier, pid: attached.app.processIdentifier, windowId: target.id)
    let tree = Ax.walk(root: root, limits: config.limits)
    let extraNodes = Ax.openMenusAndPopovers(
      of: Ax.application(attached.app.processIdentifier), window: root, limits: config.limits
    )
    let rendered = TextRenderer.render(root: tree, extras: extraNodes, limits: config.limits)
    var warnings: [[String: Any]] = []
    var record: ScreenshotRecord?
    if screenshot, !Capture.preflight() {
      warnings.append(Remediation.denied(Permission.screenRecording, launcher: Callers.launcher()?.name).json)
    } else if screenshot {
      // The tree is the answer. A screenshot that cannot be taken is reported beside it, not instead of it.
      do {
        let extras = Apps.additionalWindowIDs(for: attached.app.processIdentifier, primaryWindowId: target.id, primaryFrame: target.frame)
        record = try await Capture.captureWindow(
          pid: attached.app.processIdentifier, windowId: target.id, bounds: target.frame,
          limits: config.limits, directory: paths.screenshots, additionalWindows: extras
        )
      } catch {
        warnings.append((error as? FreeSkyError ?? FreeSkyError("captureFailed", error.localizedDescription)).json)
      }
    }
    let snapshot = Snapshot(
      app: query, bundleIdentifier: attached.app.bundleIdentifier, pid: attached.app.processIdentifier,
      windowId: target.id, windowFrame: Rect(target.frame), screenshot: record,
      elements: rendered.elements, renderedLines: rendered.lines
    )
    try store.save(snapshot, key: SnapshotStore.key(bundleIdentifier: attached.app.bundleIdentifier, pid: attached.app.processIdentifier))
    let fullText = rendered.lines.joined(separator: "\n")
    let outputText: String
    let isDiff: Bool
    if !disableDiff, let previousSnapshot {
      let diffed = TextRenderer.diff(previous: previousSnapshot, current: snapshot)
      outputText = diffed.text
      isDiff = diffed.isDiff
    } else {
      outputText = fullText
      isDiff = false
    }
    result["window"] = target.json
    result["text"] = outputText
    result["diff"] = isDiff
    result["element_count"] = rendered.elements.count
    result["truncated"] = rendered.truncated
    result["omitted_elements"] = rendered.omitted
    if let record { result["screenshot"] = record.json }
    if !warnings.isEmpty { result["warnings"] = warnings }
    result["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
    return result
  }

  // MARK: Act

  /// An action runs against the window get_app_state observed last. `windows` are the app's windows,
  /// front to back, for finding the one a point on screen lies in.
  struct Context {
    let app: NSRunningApplication
    let snapshot: Snapshot
    let window: WindowTarget
    let root: AXUIElement
    let windows: [WindowTarget]
  }

  /// Returns the window ID of the last observed snapshot for a running app, if any.
  static func lastObservedWindowId(_ paths: Paths, app query: String) async -> UInt32? {
    guard let (app, _) = try? await Apps.resolve(query, launch: false) else { return nil }
    guard let snapshot = SnapshotStore(directory: paths.cache).load(bundleId: app.bundleIdentifier, pid: app.processIdentifier),
      snapshot.pid == app.processIdentifier
    else { return nil }
    return snapshot.windowId
  }

  private static func context(_ config: AppConfig, _ paths: Paths, app query: String, windowId: UInt32? = nil) async throws -> Context {
    if Apps.isLocked() { throw FreeSkyError("screenLocked", "The screen is locked. Unlock the Mac, then call again.") }
    let (app, _) = try await Apps.resolve(query, launch: false)
    try AppPolicy.check(config, app)
    try requireAccessibility()
    try AppApproval.check(bundleId: app.bundleIdentifier, appName: app.localizedName ?? query, config: config, paths: paths)
    let store = SnapshotStore(directory: paths.cache)
    let snapshot: Snapshot?
    if let windowId {
      snapshot = store.load(bundleId: app.bundleIdentifier, pid: app.processIdentifier, windowId: windowId)
    } else {
      snapshot = store.load(bundleId: app.bundleIdentifier, pid: app.processIdentifier)
    }
    guard let snapshot, snapshot.pid == app.processIdentifier else {
      throw FreeSkyError(
        "snapshotRequired",
        "Call get_app_state for '\(query)' first; element indices and coordinates come from its result."
      )
    }
    let windows = try await Apps.windows(pid: app.processIdentifier)
    guard let window = windows.first(where: { $0.id == snapshot.windowId }), let root = window.element else {
      throw FreeSkyError("windowNotFound", "The window observed by get_app_state is gone; call get_app_state again.")
    }
    return Context(app: app, snapshot: snapshot, window: window, root: root, windows: windows)
  }

  /// Wraps every mutating action with `SessionGuard` (Esc abort + user intervention detection)
  /// and live `ActivityState` reporting for the Menu Bar. Visual cursor feedback is emitted only
  /// after action pre-checks succeed, ordered relative to the target window (never a floating border).
  private static func withActionGuard<T>(
    _ config: AppConfig, _ paths: Paths, context: Context, action: String, foreground: Bool,
    _ body: () async throws -> T
  ) async throws -> T {
    let pid = context.app.processIdentifier
    let appName = context.app.localizedName ?? context.snapshot.app
    try SessionGuard.shared.beginAction(pid: pid, foreground: foreground, config: config.ui)
    ActivityState.write(
      ActivityState(active: true, appName: appName, bundleId: context.app.bundleIdentifier, pid: pid, action: action),
      to: paths.activity
    )
    defer {
      SessionGuard.shared.endAction()
      ActivityState.clear(at: paths.activity)
      if config.ui.visualIndicator {
        ControlOverlay.shared.scheduleAutoHide()
      }
    }
    return try await body()
  }

  private static func showCursor(_ config: AppConfig, at point: CGPoint?, kind: String, windowId: UInt32) {
    guard config.ui.visualIndicator, let point else { return }
    ControlOverlay.shared.showCursorAction(
      at: point, kind: kind, targetWindowId: windowId, targetWindowLayer: Apps.windowLayer(of: windowId)
    )
  }

  private static func containerFrame(for node: AxNode, in context: Context) -> Rect {
    var rect = context.window.frame
    let dx = context.window.frame.origin.x - context.snapshot.windowFrame.x
    let dy = context.window.frame.origin.y - context.snapshot.windowFrame.y
    for area in context.snapshot.elements
    where area.role == "scrollarea" && node.path.count > area.path.count && node.path.starts(with: area.path) {
      guard let areaFrame = area.frame else { continue }
      let clipped = rect.intersection(areaFrame.cgRect.offsetBy(dx: dx, dy: dy))
      if !clipped.isNull && !clipped.isEmpty { rect = clipped }
    }
    return Rect(rect)
  }

  private static func element(_ index: Int, _ context: Context, _ config: AppConfig) throws -> (element: AXUIElement, node: AxNode) {
    guard index >= 0 else { throw argument("element_index must be a whole number from get_app_state.") }
    let resolved = try Resolver.resolve(index: index, snapshot: context.snapshot, root: context.root, limits: config.limits)
    return (resolved.element, resolved.node)
  }

  /// Where a mouse action happens: an element's hit-tested clickable point, or screenshot coordinates.
  /// When an indexed element is scrolled out of view and `config.input.autoScrollToVisible` is enabled,
  /// attempts to scroll it into view before reporting `actionFailed`.
  private static func target(_ context: Context, _ config: AppConfig, index: Int?, x: Double?, y: Double?, allowWindowCentre: Bool = false) async throws -> (point: CGPoint, element: AXUIElement?, node: AxNode?) {
    if let index {
      var found = try element(index, context, config)
      var frame = found.node.frame
      var shown: CGRect? = (frame != nil && frame!.width > 0 && frame!.height > 0)
        ? context.snapshot.shownPart(of: found.node, windowFrame: context.window.frame)
        : nil
      if shown == nil && config.input.autoScrollToVisible {
        let container = containerFrame(for: found.node, in: context)
        if Ax.scrollToVisible(found.element, containerFrame: container) {
          if let updated = Ax.rect(of: found.element), updated.width > 0, updated.height > 0 {
            found.node.frame = updated
            frame = updated
            shown = context.snapshot.shownPart(of: found.node, windowFrame: context.window.frame)
          }
          if shown == nil {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if let updated = Ax.rect(of: found.element), updated.width > 0, updated.height > 0 {
              found.node.frame = updated
              frame = updated
              shown = context.snapshot.shownPart(of: found.node, windowFrame: context.window.frame)
            }
          }
        }
      }
      guard let validFrame = frame, validFrame.width > 0, validFrame.height > 0 else {
        throw FreeSkyError(
          "actionFailed",
          "Element \(index) (\(found.node.role)) has no position on screen; pass x and y from the screenshot instead."
        )
      }
      // The pointer goes to a hit-tested clickable point inside the visible portion. An element that
      // shows nowhere, such as a row scrolled out of its list, would be clicked somewhere else.
      guard let shown else {
        throw FreeSkyError(
          "actionFailed",
          "Element \(index) (\(found.node.role)) is scrolled out of view, so there is nothing of it to point at. "
            + "Scroll it into view and call get_app_state again, or pass x and y from the screenshot.",
          details: ["index": index]
        )
      }
      let appElement = Ax.application(context.app.processIdentifier)
      let point = Ax.clickablePoint(for: found.element, in: appElement, clippedTo: Rect(shown))
        ?? CGPoint(x: shown.midX, y: shown.midY)
      return (point, found.element, found.node)
    }
    if let x, let y {
      guard x.isFinite, y.isFinite else { throw argument("x and y must be numbers: pixels in the screenshot, origin top-left.") }
      return (context.snapshot.screenPoint(x: x, y: y, windowFrame: context.window.frame), nil, nil)
    }
    if allowWindowCentre {
      return (CGPoint(x: context.window.frame.midX, y: context.window.frame.midY), nil, nil)
    }
    throw argument("Pass element_index, or both x and y (pixels in the screenshot, origin top-left).")
  }

  /// Whether an element has keyboard focus, as far as the app says: nil when it does not answer.
  private static func isFocused(_ element: AXUIElement) -> Bool? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &value) == .success, let value else { return nil }
    return CFEqual(value, kCFBooleanTrue)
  }

  /// Asks the app to give an element keyboard focus, as `--index` asks of a key action, and tells
  /// whether it did. An app that will not do it would take the keys wherever its focus already is,
  /// so the action stops and says so instead. Some apps accept the request and do nothing (a label,
  /// for example, or any element of a window that is in the background), so the answer is read back.
  @discardableResult
  private static func focus(_ element: AXUIElement, index: Int, role: String) throws -> Bool {
    if isFocused(element) == true { return true }
    let status = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard status == .success else {
      throw FreeSkyError(
        "actionFailed",
        "Element \(index), a \(role), could not be given keyboard focus: the app refused (AXError \(status.rawValue)). "
          + "Click it with `click --index \(index)` and send the keys without --index, or leave --index out to send them to whatever has focus.",
        details: ["index": index, "ax_error": status.rawValue]
      )
    }
    return isFocused(element) != false
  }

  /// Stops a key action: nothing tried gave the element keyboard focus, so the keys would go elsewhere.
  private static func refusedFocus(index: Int, role: String, why: String) -> FreeSkyError {
    FreeSkyError(
      "actionFailed",
      "Element \(index), a \(role), could not be given keyboard focus: the app \(why). "
        + "Click it with `click --index \(index)` and send the keys without --index, or leave --index out to send them to whatever has focus.",
      details: ["index": index]
    )
  }

  /// The roles of a button that opens a menu (`Ax.normalizeRole` maps `AXPopUpButton` to `"popup"`).
  private static let menuButtonRoles: Set<String> = ["popup", "popupbutton", "menubutton"]

  /// Whether a click in the background has the app believe it is in front first, as Codex decides it
  /// (`syntheticallyActivateIfNeededForSendingClick`): never when it already does; always with a modifier
  /// held; for a click by coordinates only inside web content; for any app on a button that opens a
  /// menu; and for an app that exhibits Mac Catalyst behaviour when the click may change a selection.
  private static func activates(_ context: Context, element: (element: AXUIElement, node: AxNode)?, at point: CGPoint, flags: CGEventFlags) -> Bool {
    if !flags.isEmpty { return true }
    guard let element else { return insideWebView(point, in: context) }
    if menuButtonRoles.contains(element.node.role) { return true }
    if isCatalyst(context.app.processIdentifier) { return maySelect(element.element, initialRole: element.node.role, in: context) }
    return false
  }

  /// Verifies that an element returned by `AXUIElementCopyElementAtPosition(AXApplication, ...)`
  /// belongs to `windowId` (matching `_AXUIElementGetWindow`, an ancestor window matching `windowId`
  /// or `windowRoot`, an out-of-process sheet hosted by `windowId`, or an open menu/sheet/popover
  /// owned by `pid`).
  private static func elementBelongsToWindow(
    _ element: AXUIElement, windowId: UInt32, windowRoot: AXUIElement?, pid: pid_t
  ) -> Bool {
    let directWin = Ax.windowNumber(of: element)
    if directWin == windowId { return true }
    var current: AXUIElement? = element
    var depth = 0
    while let node = current, depth < 64 {
      depth += 1
      if let root = windowRoot, CFEqual(node, root) { return true }
      if Ax.windowNumber(of: node) == windowId { return true }
      if let role = Ax.copyAttribute(node, "AXRole").value as? String {
        if role == "AXMenu" || role == "AXPopover" || role == "AXSheet" {
          var elPid: pid_t = 0
          if (AXUIElementGetPid(node, &elPid) == .success && elPid == pid) || Ax.servingProcess(node) == pid {
            return true
          }
        }
        if role == "AXWindow" { return false }
      }
      current = Ax.parent(of: node)
    }
    if directWin != nil { return false }
    var elPid: pid_t = 0
    return AXUIElementGetPid(element, &elPid) == .success && elPid == pid
  }

  /// Whether `point` on screen lies in web content of the observed window: the element there, or one
  /// it is in, is a web area. Hit-tests via `AXApplication` (since `AXUIElementCopyElementAtPosition`
  /// rejects `AXWindow` with `AXError -25201`) and verifies window ownership.
  private static func insideWebView(_ point: CGPoint, in context: Context) -> Bool {
    let pid = context.app.processIdentifier
    guard let hit = Ax.element(at: point, in: Ax.application(pid)),
      elementBelongsToWindow(hit, windowId: context.window.id, windowRoot: context.root, pid: pid)
    else { return false }
    var element: AXUIElement? = hit
    var depth = 0
    while let current = element, depth < 300 {
      depth += 1
      if (Ax.copyAttribute(current, "AXRole").value as? String) == "AXWebArea" { return true }
      element = Ax.parent(of: current)
    }
    return false
  }

  /// Whether the app answers the attribute by which a Mac Catalyst app says so.
  private static func isCatalyst(_ pid: pid_t) -> Bool {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(Ax.application(pid), "_AXExhibitsMacCatalystBehavior" as CFString, &value) == .success, let value else { return false }
    return CFEqual(value, kCFBooleanTrue)
  }

  /// The attributes by which an element says what is selected in it: the rows of a table or an outline,
  /// the cells of a browser, the children of a list or a web area.
  private static let selectionAttributes: Set<String> = ["AXSelectedRows", "AXSelectedCells", "AXSelectedChildren"]

  /// What takes no selection of its own, whatever else is said of it.
  private static let menuItemRoles: Set<String> = ["menuitem", "menubaritem"]

  /// Whether a click on `element` may change a selection (Codex's `clickingMayCauseSelection`):
  /// walks live `AXParent` links up to `context.root` so pruned containers are not missed.
  private static func maySelect(_ element: AXUIElement, initialRole: String, in context: Context) -> Bool {
    var current: AXUIElement? = element
    var depth = 0
    while let el = current, depth < 300 {
      depth += 1
      let role = depth == 1
        ? initialRole
        : ((Ax.copyAttribute(el, "AXRole").value as? String).map(Ax.normalizeRole) ?? "")
      if selectable(el, role: role) || names(in: el).contains(where: selectionAttributes.contains) { return true }
      if CFEqual(el, context.root) { break }
      current = Ax.parent(of: el)
    }
    return false
  }

  /// Whether `AXSelected` can be set on the element, which is also what says it is supported. A menu item
  /// has it and is left out: selecting one is not what a click into a window is for.
  private static func selectable(_ element: AXUIElement, role: String) -> Bool {
    guard !menuItemRoles.contains(role) else { return false }
    var settable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue
  }

  /// The attributes the element has, none when it does not say.
  private static func names(in element: AXUIElement) -> Set<String> {
    var copy: CFArray?
    guard AXUIElementCopyAttributeNames(element, &copy) == .success else { return [] }
    return Set((copy as? [String]) ?? [])
  }

  private static func useForeground(_ requested: Bool?, _ config: AppConfig) -> Bool {
    requested ?? config.input.foregroundFallback
  }

  private static func button(_ name: String) throws -> CGMouseButton {
    switch name.trimmingCharacters(in: .whitespaces).lowercased() {
    case "", "left", "l": return .left
    case "right", "r": return .right
    case "middle", "m", "center": return .center
    default: throw argument("mouse_button must be left, right or middle.")
    }
  }

  private static func direction(_ name: String) throws -> String {
    switch name.trimmingCharacters(in: .whitespaces).lowercased() {
    case "up", "u": return "up"
    case "down", "d": return "down"
    case "left", "l": return "left"
    case "right", "r": return "right"
    default: throw argument("direction must be up, down, left or right.")
    }
  }

  /// A plain click on a control that supports AXPress goes through accessibility, which works while the app is in the background.
  private static func pressViaAccessibility(_ element: AXUIElement, _ node: AxNode) -> Bool {
    guard node.actions.contains(where: { $0.caseInsensitiveCompare("AXPress") == .orderedSame }) else { return false }
    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
  }

  /// How input reached the app. Whether an app in the background acted on posted events is for
  /// `get_app_state` to tell: the result says what was sent, not what the app did with it.
  private static func delivery(_ context: Context, foreground: Bool) -> [String: Any] {
    ["ok": true, "delivered": foreground ? "foreground" : "background", "app_active": context.app.isActive]
  }

  static func click(
    _ config: AppConfig, _ paths: Paths, app query: String, index: Int?, x: Double?, y: Double?,
    mouseButton: String, count: Int, modifiers: String?, foreground requested: Bool?,
    heldKey: String? = nil, duration: Double? = nil
  ) async throws -> [String: Any] {
    // Arguments are validated before anything is touched, so a bad call fails fast without permissions.
    let flags = try Keys.flags(forModifiers: modifiers ?? "")
    let (heldFlags, heldSpec) = try Keys.resolveHeldKey(heldKey)
    if let duration, (!duration.isFinite || duration < 0) {
      throw argument("duration must be a non-negative finite number of seconds.")
    }
    let mouse = try button(mouseButton)
    let foreground = useForeground(requested, config)
    guard (1...3).contains(count) else { throw argument("click_count must be 1, 2 or 3.") }
    let context = try await context(config, paths, app: query)
    return try await withActionGuard(config, paths, context: context, action: "click", foreground: foreground) {
      let (point, element, node) = try await target(context, config, index: index, x: x, y: y)
      let combinedFlags = flags.union(heldFlags)
      let isMenuButton = node.map { menuButtonRoles.contains($0.role) } ?? false
      let canAxPress = element != nil && node != nil
        && combinedFlags.isEmpty && heldSpec == nil && (duration ?? 0) <= 0 && mouse == .left && count == 1
        && node!.actions.contains(where: { $0.caseInsensitiveCompare("AXPress") == .orderedSame })
      if canAxPress, let element, let node {
        if foreground {
          guard await Input.bringToFront(context.app) else {
            throw FreeSkyError(
              "foregroundUnavailable",
              "macOS did not bring '\(context.app.localizedName ?? query)' to the front before clicking element \(index ?? -1)."
            )
          }
        }
        if pressViaAccessibility(element, node) {
          showCursor(config, at: point, kind: "click", windowId: Ax.windowNumber(of: element) ?? context.window.id)
          if !foreground && isMenuButton {
            let menuOwner = Ax.servingProcess(element)
            AppFocuses.of(context.app.processIdentifier).suppressMenuDismissal(
              for: 5.0, menuPid: menuOwner == context.app.processIdentifier ? nil : menuOwner
            )
          }
          var pressed: [String: Any] = ["ok": true, "method": "ax_press", "app_active": context.app.isActive]
          if foreground { pressed["delivered"] = "foreground" }
          if let index { pressed["element_index"] = index }
          return pressed
        }
      }
      let named = element.map { (element: $0, node: node!) }
      let activation = activation(context, needed: !foreground && activates(context, element: named, at: point, flags: combinedFlags))
      let aim = foreground ? nil : try pointer(context, at: point)
      showCursor(config, at: point, kind: "click", windowId: aim?.window.id ?? context.window.id)
      let sent = try await Input.click(
        pid: context.app.processIdentifier, at: point, button: mouse, count: count, flags: flags, foreground: foreground, app: context.app,
        window: aim?.window, activation: activation, pointerProcess: aim?.process,
        heldKey: heldKey, duration: duration
      )
      if !foreground && isMenuButton {
        let menuOwner = element.flatMap(Ax.servingProcess)
        AppFocuses.of(context.app.processIdentifier).suppressMenuDismissal(
          for: 5.0, menuPid: menuOwner == context.app.processIdentifier ? nil : menuOwner
        )
      }
      var result = delivery(context, foreground: foreground).merging(sent) { _, new in new }
      if let index { result["element_index"] = index }
      return result
    }
  }

  static func drag(_ config: AppConfig, _ paths: Paths, app query: String, fromIndex: Int?, fromX: Double?, fromY: Double?, toX: Double?, toY: Double?, mouseButton: String, foreground requested: Bool?) async throws -> [String: Any] {
    let mouse = try button(mouseButton)
    guard let toX, let toY, toX.isFinite, toY.isFinite else { throw argument("to_x and to_y are required: pixels in the screenshot, origin top-left.") }
    let context = try await context(config, paths, app: query)
    let foreground = useForeground(requested, config)
    return try await withActionGuard(config, paths, context: context, action: "drag", foreground: foreground) {
      let (start, fromElement, from) = try await target(context, config, index: fromIndex, x: fromX, y: fromY)
      let end = context.snapshot.screenPoint(x: toX, y: toY, windowFrame: context.window.frame)
      let named = fromElement.map { (element: $0, node: from!) }
      let activation = activation(context, needed: !foreground && activates(context, element: named, at: start, flags: []))
      let aim = foreground ? nil : try pointer(context, at: start)
      let cursorWindow = aim?.window.id ?? context.window.id
      showCursor(config, at: start, kind: "drag", windowId: cursorWindow)
      let sent = try await Input.drag(
        pid: context.app.processIdentifier, from: start, to: end, button: mouse, foreground: foreground, app: context.app,
        window: aim?.window, activation: activation, pointerProcess: aim?.process
      )
      showCursor(config, at: end, kind: "drag", windowId: cursorWindow)
      return delivery(context, foreground: foreground).merging(sent) { _, new in new }
    }
  }

  static func scroll(_ config: AppConfig, _ paths: Paths, app query: String, index: Int?, x: Double?, y: Double?, direction name: String, pages: Double?, lines: Int?, foreground requested: Bool?) async throws -> [String: Any] {
    let way = try direction(name)
    let distance: Int
    if let lines {
      guard lines > 0, lines <= 10_000 else { throw argument("lines must be between 1 and 10000.") }
      distance = lines
    } else if let pages {
      guard pages.isFinite, pages > 0, pages <= 333 else { throw argument("pages must be greater than 0 and at most 333.") }
      distance = max(1, Int((pages * 30.0).rounded()))
    } else {
      distance = 30
    }
    let context = try await context(config, paths, app: query)
    let foreground = useForeground(requested, config)
    return try await withActionGuard(config, paths, context: context, action: "scroll", foreground: foreground) {
      let (point, _, _) = try await target(context, config, index: index, x: x, y: y, allowWindowCentre: true)
      let aim = foreground ? nil : try pointer(context, at: point)
      showCursor(config, at: point, kind: "scroll", windowId: aim?.window.id ?? context.window.id)
      let sent = try await Input.scroll(
        pid: context.app.processIdentifier, at: point, direction: way, lines: distance, foreground: foreground, app: context.app,
        window: aim?.window, pointerProcess: aim?.process
      )
      var result = delivery(context, foreground: foreground).merging(sent) { _, new in new }
      result["direction"] = way
      result["lines"] = distance
      return result
    }
  }

  /// The window get_app_state observed, using its live frame as the events of an action name it.
  private static func window(_ context: Context) -> SynthesizedEvent.Window {
    SynthesizedEvent.Window(id: context.window.id, frame: context.window.frame)
  }

  /// Where the pointer events of an action at `point` go, as Codex's `target(forMouseEventAt:)` decides
  /// (`Pointer.target`): the window of the app at the point, and the process that serves what is there
  /// when that is another one. Hit-tests via `AXApplication` (NOT `AXWindow`, which returns AXError
  /// -25201) and verifies that the returned element belongs to `shown` or an open menu/sheet/popover.
  private static func pointer(_ context: Context, at point: CGPoint) throws -> (window: SynthesizedEvent.Window, process: pid_t?) {
    let app = context.app.processIdentifier
    guard let shown = Apps.shownWindows(pid: app).first(where: { $0.frame.contains(point) }) else { throw missed(.outside, context, at: point) }
    let own = context.windows.first { $0.id == shown.id }?.element
    let rawElement = Ax.element(at: point, in: Ax.application(app))
    let element = rawElement.flatMap {
      elementBelongsToWindow($0, windowId: shown.id, windowRoot: own, pid: app) ? $0 : nil
    }
    let frontmost = Apps.windowAt(point: point) == shown.id
    let wide = frontmost ? Ax.element(at: point) : nil
    func served(_ element: AXUIElement) -> Pointer.Target? {
      Ax.outOfProcessWindow(of: element, app: app).map { Pointer.Target(pid: $0.pid, window: $0.window) }
    }
    let facts = Pointer.Facts(
      app: app, safari: context.app.bundleIdentifier == "com.apple.Safari",
      window: Pointer.Target(pid: own.flatMap(Ax.servingProcess) ?? app, window: shown.id),
      element: element != nil, served: element.flatMap { Ax.child($0, index: 0).flatMap(served) ?? served($0) },
      wideElement: wide != nil, wideServed: wide.flatMap(served), frontmost: frontmost
    )
    let target: Pointer.Target
    do { target = try Pointer.target(facts) } catch let miss as Pointer.Miss { throw missed(miss, context, at: point) }
    let frame = target.window == shown.id ? shown.frame : (Apps.windowFrame(target.window) ?? shown.frame)
    let process = target.pid == app ? nil : target.pid
    let window = process.map { Pointer.window(for: target, hostedIn: frame, owned: Apps.windows(pid: $0)) } ?? target.window
    return (SynthesizedEvent.Window(id: window, frame: frame), process)
  }

  /// Why the pointer events of an action were not sent: the point is not where a click would reach the
  /// app's own window. Codex refuses such a point too.
  private static func missed(_ miss: Pointer.Miss, _ context: Context, at point: CGPoint) -> FreeSkyError {
    let name = context.app.localizedName ?? "The app"
    let at = ["x": point.x, "y": point.y] as [String: Any]
    switch miss {
    case .outside:
      return FreeSkyError(
        "pointCovered",
        "No window of \(name) that is on screen contains the point (\(Int(point.x)), \(Int(point.y))); nothing was sent. "
          + "The window may be minimized or on another Space. Show it and call get_app_state again, or use element_index.",
        details: ["reason": "outside_window", "point": at]
      )
    case .covered:
      let owner = Apps.ownerOfHit(at: point)
      let coverer = owner.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "nothing"
      var details: [String: Any] = ["reason": "covered", "covering_app": coverer, "point": at]
      if let owner { details["covering_pid"] = Int(owner) }
      return FreeSkyError(
        "pointCovered",
        "\(name)'s window is not the one a click at (\(Int(point.x)), \(Int(point.y))) would reach: \(owner == nil ? "it is not shown there" : "\(coverer)'s window is drawn over the point"). "
          + "Nothing was sent. Bring \(name)'s window to the front or move the other one aside and call get_app_state again, "
          + "or click by element_index, which goes through accessibility.",
        details: details
      )
    case .nothing:
      return FreeSkyError(
        "pointCovered",
        "Nothing in \(name) lies at the point (\(Int(point.x)), \(Int(point.y))); nothing was sent. Call get_app_state again, or use element_index.",
        details: ["reason": "no_element", "point": at]
      )
    }
  }

  /// What an action does first when the app must believe it is active for it: it names the window,
  /// and clicks where the window says a click activates it. Nil for an action that needs neither.
  private static func activation(_ context: Context, needed: Bool = true) -> Input.Activation? {
    needed ? Input.Activation(window: window(context), point: SynthesizedEvent.activationPoint(of: context.root)) : nil
  }

  /// Keyboard actions focus the named element first, then deliver to the app's focused control. The
  /// element that was named is returned, and whether this call told the app it became active: it is
  /// the control whose serving process gets the keys, and the result says what was told.
  @discardableResult
  private static func prepareKeyboard(_ index: Int?, _ context: Context, _ config: AppConfig, foreground: Bool) async throws -> (focused: AXUIElement?, told: Bool) {
    guard let index else { return (nil, false) }
    let found = try element(index, context, config)
    // Codex makes the app believe it is in front before it gives a field the focus, and leaves it so.
    var told = false
    if !foreground { told = try await Input.believe(pid: context.app.processIdentifier, window: window(context), point: SynthesizedEvent.activationPoint(of: context.root)) }
    if try focus(found.element, index: index, role: found.node.role) { return (found.element, told) }
    // The app did not move the keyboard focus. A click on the element, posted to its window, does move
    // it in an app that is in the background; one in front was already asked, and answered.
    if !foreground, let frame = found.node.frame, frame.width > 0, frame.height > 0, let aim = context.snapshot.shownPart(of: found.node, windowFrame: context.window.frame) {
      let point = CGPoint(x: aim.midX, y: aim.midY)
      // A point another window is drawn over is not clicked, as for any click; the focus is then reported as not moved.
      if let place = try? pointer(context, at: point) {
        _ = try await Input.click(
          pid: context.app.processIdentifier, at: point, button: .left, count: 1, flags: [], foreground: false,
          app: context.app, window: place.window, pointerProcess: place.process
        )
      }
      if isFocused(found.element) == true { return (found.element, told) }
    }
    throw refusedFocus(index: index, role: found.node.role, why: "accepted the request but did not move keyboard focus to it")
  }

  /// The process that gets the keys of a keyboard action: the app, unless another one serves the
  /// control with keyboard focus, as with a save panel. Codex's rule; the control the action named is
  /// the focused one, and without one the app is asked.
  private static func keyProcess(_ context: Context, foreground: Bool, focused: AXUIElement?) -> pid_t {
    foreground ? context.app.processIdentifier : Ax.keyboardTarget(pid: context.app.processIdentifier, focused: focused)
  }

  static func typeText(_ config: AppConfig, _ paths: Paths, app query: String, index: Int?, text: String, foreground requested: Bool?) async throws -> [String: Any] {
    guard let content = nonEmpty(text) else { throw argument("text is required.") }
    let context = try await context(config, paths, app: query)
    let foreground = useForeground(requested, config)
    return try await withActionGuard(config, paths, context: context, action: "type", foreground: foreground) {
      let prepared = try await prepareKeyboard(index, context, config, foreground: foreground)
      if let el = prepared.focused, let rect = Ax.rect(of: el), rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "type", windowId: context.window.id)
      }
      let typed = try await Input.typeText(
        pid: context.app.processIdentifier, content, foreground: foreground, app: context.app, activation: activation(context),
        keyProcess: keyProcess(context, foreground: foreground, focused: prepared.focused)
      )
      var result = delivery(context, foreground: foreground).merging(typed) { _, new in new }
      if prepared.told { result["focus"] = "active" }
      result["typed_characters"] = content.count
      return result
    }
  }

  static func pressKey(
    _ config: AppConfig, _ paths: Paths, app query: String, index: Int?, key: String,
    foreground requested: Bool?, duration: Double? = nil
  ) async throws -> [String: Any] {
    let spec = try Keys.spec(key)
    if let duration, (!duration.isFinite || duration < 0) {
      throw argument("duration must be a non-negative finite number of seconds.")
    }
    let context = try await context(config, paths, app: query)
    let foreground = useForeground(requested, config)
    return try await withActionGuard(config, paths, context: context, action: "press", foreground: foreground) {
      let prepared = try await prepareKeyboard(index, context, config, foreground: foreground)
      if let el = prepared.focused, let rect = Ax.rect(of: el), rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "type", windowId: context.window.id)
      }
      let pressed = try await Input.press(
        pid: context.app.processIdentifier, spec, foreground: foreground, app: context.app, activation: activation(context),
        keyProcess: keyProcess(context, foreground: foreground, focused: prepared.focused),
        duration: duration
      )
      var result = delivery(context, foreground: foreground).merging(pressed) { _, new in new }
      if prepared.told { result["focus"] = "active" }
      result["key"] = key
      return result
    }
  }

  static func paste(_ config: AppConfig, _ paths: Paths, app query: String, index: Int?, text: String, format: String, foreground requested: Bool?) async throws -> [String: Any] {
    guard let content = nonEmpty(text) else { throw argument("text is required.") }
    let normalizedFormat: String
    switch format.trimmingCharacters(in: .whitespaces).lowercased() {
    case "", "text", "txt", "plain": normalizedFormat = "text"
    case "html": normalizedFormat = "html"
    case "md", "markdown": normalizedFormat = "md"
    default: throw argument("format must be text, md or html.")
    }
    let context = try await context(config, paths, app: query)
    let foreground = useForeground(requested, config)
    return try await withActionGuard(config, paths, context: context, action: "paste", foreground: foreground) {
      let prepared = try await prepareKeyboard(index, context, config, foreground: foreground)
      if let el = prepared.focused, let rect = Ax.rect(of: el), rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "type", windowId: context.window.id)
      }
      let pasted = try await Input.paste(
        pid: context.app.processIdentifier, content, format: normalizedFormat, foreground: foreground, app: context.app, activation: activation(context),
        keyProcess: keyProcess(context, foreground: foreground, focused: prepared.focused)
      )
      var result = delivery(context, foreground: foreground).merging(pasted) { _, new in new }
      if prepared.told { result["focus"] = "active" }
      return result
    }
  }

  private static let browserBundleIds: Set<String> = [
    "com.apple.Safari",
    "com.apple.SafariTechnologyPreview",
    "com.google.Chrome",
    "com.google.Chrome.canary",
    "com.google.Chrome.beta",
    "org.chromium.Chromium",
    "company.thebrowser.Browser",
    "company.thebrowser.dia",
    "com.openai.atlas",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "org.mozilla.firefox",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
    "app.zen-browser.zen",
  ]

  private static func isSearchOrAddressField(_ node: AxNode, bundleId: String?) -> Bool {
    if node.role == "searchfield" { return true }
    if node.subrole?.caseInsensitiveCompare("AXSearchField") == .orderedSame { return true }
    if let bundleId, browserBundleIds.contains(bundleId) {
      let id = (node.identifier ?? "").lowercased()
      if id.contains("address") || id.contains("search") || id.contains("web_browser_address_and_search_field") {
        return true
      }
      let desc = (node.description ?? "").lowercased()
      if desc.contains("address and search") || desc.contains("smart search field") {
        return true
      }
    }
    return false
  }

  static func setValue(
    _ config: AppConfig, _ paths: Paths, app query: String, index: Int, value: String, submit: Bool? = nil
  ) async throws -> [String: Any] {
    let context = try await context(config, paths, app: query)
    return try await withActionGuard(config, paths, context: context, action: "set_value", foreground: false) {
      let found = try element(index, context, config)
      var settable = DarwinBoolean(false)
      guard
        AXUIElementIsAttributeSettable(found.element, kAXValueAttribute as CFString, &settable) == .success,
        settable.boolValue
      else {
        throw FreeSkyError("actionFailed", "Element \(index) (\(found.node.role)) does not accept a value; click it and use type_text instead.")
      }
      if isFocused(found.element) != true {
        _ = AXUIElementSetAttributeValue(found.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      }
      let status = AXUIElementSetAttributeValue(found.element, kAXValueAttribute as CFString, value as CFTypeRef)
      guard status == .success else {
        throw FreeSkyError("actionFailed", "The value of element \(index) could not be set (AXError \(status.rawValue)).")
      }
      if let rect = found.node.frame, rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "type", windowId: context.window.id)
      }
      var result: [String: Any] = ["ok": true, "element_index": index, "value": value]
      let isSearchField = isSearchOrAddressField(found.node, bundleId: context.app.bundleIdentifier)
      let shouldSubmit = (submit == true) || (isSearchField && (submit ?? config.input.autosubmitSearchFields))
      if shouldSubmit {
        var submitted = false
        if AXUIElementPerformAction(found.element, "AXConfirm" as CFString) == .success {
          submitted = true
        } else {
          _ = try? focus(found.element, index: index, role: found.node.role)
          if let returnSpec = try? Keys.spec("Return") {
            _ = try? await Input.press(
              pid: context.app.processIdentifier, returnSpec, foreground: false, app: context.app,
              activation: activation(context),
              keyProcess: keyProcess(context, foreground: false, focused: found.element)
            )
            submitted = true
          }
        }
        if submitted {
          result["submitted"] = true
          if config.input.waitForSettle {
            await Ax.waitForSettle(pid: context.app.processIdentifier, root: context.root)
          }
        }
      }
      return result
    }
  }

  private static func utf16Offset(_ string: String, _ index: String.Index) -> Int {
    index.samePosition(in: string.utf16).map { string.utf16.distance(from: string.utf16.startIndex, to: $0) } ?? 0
  }

  static func selectText(_ config: AppConfig, _ paths: Paths, app query: String, index: Int, text: String, prefix: String?, suffix: String?, selectionType: String) async throws -> [String: Any] {
    guard let content = nonEmpty(text) else { throw argument("text is required.") }
    let kind: String
    switch selectionType.trimmingCharacters(in: .whitespaces).lowercased() {
    case "", "text": kind = "text"
    case "cursor_before", "before": kind = "cursor_before"
    case "cursor_after", "after": kind = "cursor_after"
    default: throw argument("selection_type must be text, cursor_before or cursor_after.")
    }
    let context = try await context(config, paths, app: query)
    return try await withActionGuard(config, paths, context: context, action: "select_text", foreground: false) {
      let found = try element(index, context, config)
      if config.input.autoScrollToVisible,
        context.snapshot.shownPart(of: found.node, windowFrame: context.window.frame) == nil
      {
        _ = Ax.scrollToVisible(found.element, containerFrame: containerFrame(for: found.node, in: context))
      }
      // Codex makes the app believe it is in front before it selects, and leaves it so.
      let told = try await Input.believe(pid: context.app.processIdentifier, window: window(context), point: SynthesizedEvent.activationPoint(of: context.root))
      try focus(found.element, index: index, role: found.node.role)
      guard let value = Ax.copyAttribute(found.element, "AXValue").value as? String else {
        throw FreeSkyError("actionFailed", "Element \(index) (\(found.node.role)) has no text to select in.")
      }
      let prefixText = prefix ?? ""
      let suffixText = suffix ?? ""
      let phrase = prefixText + content + suffixText
      var matches: [Range<String.Index>] = []
      var cursor = value.startIndex
      while cursor < value.endIndex, let range = value.range(of: phrase, range: cursor..<value.endIndex) {
        matches.append(range)
        cursor = value.index(after: range.lowerBound)
      }
      guard let chosen = matches.first else {
        throw FreeSkyError("actionFailed", "'\(phrase)' was not found in element \(index).", details: ["value": String(value.prefix(200))])
      }
      guard matches.count == 1 else {
        throw FreeSkyError(
          "actionFailed",
          "'\(phrase)' occurs \(matches.count) times in element \(index). Add prefix or suffix to name the one you mean."
        )
      }
      let contentStart = value.index(chosen.lowerBound, offsetBy: prefixText.count)
      let contentEnd = value.index(contentStart, offsetBy: content.count)
      let anchor = kind == "cursor_after" ? contentEnd : contentStart
      var range = CFRange(
        location: utf16Offset(value, anchor),
        length: kind == "text" ? utf16Offset(value, contentEnd) - utf16Offset(value, contentStart) : 0
      )
      guard let axRange = AXValueCreate(.cfRange, &range) else {
        throw FreeSkyError("actionFailed", "The selection could not be prepared.")
      }
      let status = AXUIElementSetAttributeValue(found.element, "AXSelectedTextRange" as CFString, axRange)
      guard status == .success else {
        throw FreeSkyError(
          "actionFailed",
          "The selection could not be set (AXError \(status.rawValue)); click into the text and use shift+arrow keys instead."
        )
      }
      if let rect = Ax.rect(of: found.element) ?? found.node.frame, rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "type", windowId: context.window.id)
      }
      return ["ok": true, "element_index": index, "selection_type": kind, "selected": kind == "text" ? content : "", "focus": told ? "active" : "held"]
    }
  }

  static func performSecondaryAction(_ config: AppConfig, _ paths: Paths, app query: String, index: Int, action: String) async throws -> [String: Any] {
    let wanted = (nonEmpty(action) ?? "").lowercased().replacingOccurrences(of: " ", with: "")
    guard !wanted.isEmpty else { throw argument("action is required; use a name from the element's `Secondary Actions`.") }
    let context = try await context(config, paths, app: query)
    return try await withActionGuard(config, paths, context: context, action: "perform_action", foreground: false) {
      let found = try element(index, context, config)
      let expected = wanted.hasPrefix("ax") ? wanted : "ax" + wanted
      guard let name = found.node.actions.first(where: { $0.lowercased().replacingOccurrences(of: " ", with: "") == expected }) else {
        throw FreeSkyError(
          "actionFailed",
          "Element \(index) (\(found.node.role)) does not offer action '\(action)'. "
            + "Its secondary actions: \(TextRenderer.secondaryActions(found.node).joined(separator: ", "))."
        )
      }
      let status = AXUIElementPerformAction(found.element, name as CFString)
      guard status == .success else {
        throw FreeSkyError("actionFailed", "Action '\(name)' on element \(index) failed (AXError \(status.rawValue)).")
      }
      if let rect = found.node.frame, rect.width > 0, rect.height > 0 {
        showCursor(config, at: CGPoint(x: rect.midX, y: rect.midY), kind: "click", windowId: context.window.id)
      }
      if name.caseInsensitiveCompare("AXShowMenu") == .orderedSame {
        let menuOwner = Ax.servingProcess(found.element)
        AppFocuses.of(context.app.processIdentifier).suppressMenuDismissal(
          for: 5.0, menuPid: menuOwner == context.app.processIdentifier ? nil : menuOwner
        )
      }
      return ["ok": true, "element_index": index, "action": name]
    }
  }

  // MARK: Setup

  /// Whether FreeSky can work from here. A freesky that lacks a permission hands its work to the
  /// detached instance, so what counts is whether either of the two has it.
  static func doctor(_ config: AppConfig, _ paths: Paths, requestAccessibility: Bool, requestScreenRecording: Bool) async -> [String: Any] {
    let here = Access.current()
    // A prompt is shown for the app it is asked from, so it is asked from the detached instance:
    // that is the one whose grants every freesky can use.
    var app: [String: Any]?
    var unavailable: String?
    do {
      if requestAccessibility || requestScreenRecording {
        var report = try await Worker.request(config: config, paths: paths, accessibility: requestAccessibility, screenRecording: requestScreenRecording).json
        if report["accessibility"] as? Bool == true { report = try await Worker.selfcheck(config: config, paths: paths) }
        app = report
      } else if !here.accessibility || !here.screenRecording {
        // The instance is the one whose grants every freesky can use, so it is asked what it has, and
        // whether reads really work there: a grant macOS reports is not the same as apps answering.
        app = try await Worker.selfcheck(config: config, paths: paths)
      }
    } catch {
      unavailable = (error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)).message
    }
    let effective = Access(
      accessibility: here.accessibility || (app?["accessibility"] as? Bool ?? false),
      screenRecording: here.screenRecording || (app?["screen_recording"] as? Bool ?? false)
    )
    // Reads are judged where the grant is: here, or in the instance.
    let reads: [String: Any]? = here.accessibility ? readability() : app
    let chain = Callers.chain()
    let denial = Callers.evaluate(config, chain: chain)
    let launcher = Callers.launcher()
    // Watching what the app in front is given needs no grant of its own, and is known only by trying it
    // where events are posted: here, or in the instance when this process lacks the grant.
    let watching = here.accessibility ? Settle.canWatch() : (app?["event_taps"] as? Bool ?? false)
    // Holding back what apps are told about the keyboard is known the same way.
    let holding = here.accessibility ? FocusStealPreventer.canHoldBack() : (app?["focus_taps"] as? Bool ?? false)
    let next: String
    if !effective.accessibility {
      next = Remediation.accessibility(launcher: nil)
    } else if !effective.screenRecording {
      next = Remediation.screenRecording(launcher: nil)
    } else if reads?["readable"] as? Bool == false {
      let where_ = here.accessibility ? "this process" : "FreeSky's background instance"
      next = "macOS reports the Accessibility grant, but apps do not answer its reads from \(where_): "
        + "\(reads?["probe"] ?? "?") \(reads?["why"] ?? "could not be read."). Try again in a minute with `freesky doctor`. "
        + "If it stays like this, this output is what to report."
    } else if !watching || !holding {
      next = "macOS lets FreeSky read and operate apps here, but not watch the events they are given or hold any back, so FreeSky "
        + "will not wait for the app you are using to be left alone before a click in another app, and cannot keep the keyboard "
        + "with that app when another one takes it. Nothing has to be set up for that."
    } else if let denial {
      next = denial.message
    } else {
      next = "Nothing to set up: FreeSky can observe and operate apps."
    }
    var report: [String: Any] = [
      "version": freeskyVersion,
      "system": ProcessInfo.processInfo.operatingSystemVersionString,
      "executable": Callers.ownExecutable(),
      "config": paths.configFile.path,
      // The app macOS checks this process's grants against; absent when FreeSky was launched as its own app.
      "launched_by": launcher.map { process in
        ["name": process.name ?? "", "bundle_identifier": process.bundleIdentifier ?? "", "executable": process.executable ?? ""]
      } ?? NSNull(),
      "permissions": [
        "this_process": here.accessibility
          ? here.json.merging(reads ?? [:]) { _, new in new }.merging(["event_taps": watching, "focus_taps": holding]) { _, new in new } : here.json,
        "freesky_app": (app as Any?) ?? NSNull(),
      ],
      "accessibility": effective.accessibility,
      "screen_recording": effective.screenRecording,
      "callers": [
        "mode": config.callers.mode, "allow": config.callers.allow,
        "chain": Callers.describe(chain), "admitted": denial == nil,
      ],
      "next_step": next,
    ]
    if let unavailable { report["background_instance"] = unavailable }
    return report
  }

  /// Whether accessibility reads work in this process, read off an app that is running.
  static func readability() -> [String: Any] { Apps.readability() }

  /// Adds or removes one allowlist entry; `entry` is a bundle identifier or an executable path.
  static func allowCaller(_ paths: Paths, _ entry: String, remove: Bool) throws -> [String: Any] {
    let trimmed = entry.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else {
      throw argument("Pass a bundle identifier (com.example.agent) or an executable path (/opt/homebrew/bin/agent).")
    }
    var config = try AppConfig.load(paths)
    let exists = config.callers.allow.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    if remove {
      config.callers.allow.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    } else if !exists {
      config.callers.allow.append(trimmed)
    }
    try AppConfig.write(config, to: paths.configFile)
    return ["ok": true, "config": paths.configFile.path, "mode": config.callers.mode, "allow": config.callers.allow]
  }

  /// Switches caller policy between `"open"` (all same-user agents) and `"allowlist"`.
  static func setCallerMode(_ paths: Paths, _ mode: String) throws -> [String: Any] {
    let normalized = mode.trimmingCharacters(in: .whitespaces).lowercased()
    guard normalized == "open" || normalized == "allowlist" else {
      throw argument("Caller mode must be 'open' or 'allowlist', got '\(mode)'.")
    }
    var config = try AppConfig.load(paths)
    config.callers.mode = normalized
    try AppConfig.write(config, to: paths.configFile)
    return ["ok": true, "config": paths.configFile.path, "mode": config.callers.mode, "allow": config.callers.allow]
  }

  /// Switches per-app interactive approval mode between `"none"` and `"prompt"`.
  static func setAppApproval(_ mode: String, paths: Paths) throws -> [String: Any] {
    guard let normalized = AppsConfig.normalizeApproval(mode) else {
      throw argument("App approval mode must be 'none' or 'prompt', got '\(mode)'.")
    }
    var config = try AppConfig.load(paths)
    config.apps.approval = normalized
    try AppConfig.write(config, to: paths.configFile)
    return [
      "ok": true,
      "config": paths.configFile.path,
      "approval": config.apps.approval,
      "approved": config.apps.approved,
    ]
  }
}
