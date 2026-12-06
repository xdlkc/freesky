import AppKit
import ApplicationServices
import CoreGraphics

/// One accessibility element as FreeSky observed it. `path` is the chain of
/// child indices from the window root; later calls re-walk it to find the
/// element again without keeping AX objects alive between processes.
struct AxNode {
  var role = ""
  var subrole: String?
  var identifier: String?
  var title: String?
  /// What a control without a title is called, such as a window's close button.
  var description: String?
  var value: String?
  var help: String?
  var enabled: Bool?
  var focused: Bool?
  var selected: Bool?
  var expanded: Bool?
  var actions: [String] = []
  var frame: CGRect?
  var path: [Int] = []
  var children: [AxNode] = []
  var childrenTruncated = false

  init(path: [Int] = []) {
    self.path = path
  }
}

enum Ax {
  static let attributeNames = [
    "AXRole", "AXSubrole", "AXIdentifier", "AXTitle", "AXValue", "AXHelp",
    "AXEnabled", "AXFocused", "AXSelected", "AXExpanded", "AXPosition", "AXSize", "AXDescription",
  ]

  private static var rtldDefault: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: -2) }

  /// Sets the process-wide default Accessibility messaging timeout so window and child elements
  /// (which do not inherit per-application timeouts) never stall `@MainActor` for the 6s default.
  static func configureTimeouts(_ timeout: Float = 1.0) {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout)
  }

  static func application(_ pid: pid_t) -> AXUIElement {
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 1.0)
    return element
  }

  /// The process that gets the keys of a keyboard action on the app with `pid`. It is the app itself,
  /// unless another process serves the control that has keyboard focus: a save panel's content is, and
  /// the app passes no keys on to it. Codex's rule: the nearest element in the focused control's parent
  /// chain, itself included, that a running application which has finished launching serves, whatever
  /// its activation policy. A process that is not one, or has not finished launching, does not count,
  /// and the chain goes on.
  /// - Parameter focused: The control with keyboard focus when the caller knows it. Otherwise the app
  ///   is asked, which names none while it has no key window.
  static func keyboardTarget(pid: pid_t, focused: AXUIElement? = nil) -> pid_t {
    guard let element = focused ?? elementOf(copyAttribute(application(pid), "AXFocusedUIElement").value) else { return pid }
    guard let (_, serving) = served(byRunning: element), serving != pid else { return pid }
    return serving
  }

  /// The element at `point` on screen: inside `scope`, or anywhere when no scope is named. A scope keeps
  /// the hit test to what the caller is looking at, as an observed window: what another app shows over
  /// that point does not answer for it.
  static func element(at point: CGPoint, in scope: AXUIElement? = nil) -> AXUIElement? {
    var found: AXUIElement?
    let start = scope ?? AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(start, 1.0)
    guard AXUIElementCopyElementAtPosition(start, Float(point.x), Float(point.y), &found) == .success else { return nil }
    return found
  }

  /// The window of the app with `pid` that has the keyboard: nil while it has none.
  static func focusedWindow(of pid: pid_t) -> AXUIElement? {
    elementOf(copyAttribute(application(pid), "AXFocusedWindow").value)
  }

  /// Whether the app with `pid` says it is the frontmost one: its `AXFrontmost` attribute. Nil when it
  /// does not say: the attribute is not supported, or has no value. Any other answer is an error, as it
  /// is for Codex.
  static func believesFrontmost(_ pid: pid_t) throws -> Bool? {
    let (value, error) = copyAttribute(application(pid), "AXFrontmost")
    switch error {
    case .success: return value as? Bool
    case .noValue, .attributeUnsupported: return nil
    case let other: throw SettleFailure.unreadable(other)
    }
  }

  /// `_AXUIElementGetWindow`: the number of the window an element is, as the window server knows it.
  /// Not in the SDK, so looked up at run time. Nil when it is missing or does not answer.
  private static let windowNumberOf: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = dlsym(
    rtldDefault, "_AXUIElementGetWindow"
  ).map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self) }

  static func windowNumber(of element: AXUIElement) -> CGWindowID? {
    guard let windowNumberOf else { return nil }
    var number: CGWindowID = 0
    return windowNumberOf(element, &number) == .success ? number : nil
  }

  /// The element `element` is in; nil for the application.
  static func parent(of element: AXUIElement) -> AXUIElement? {
    elementOf(copyAttribute(element, "AXParent").value)
  }

  /// `_AXUIElementGetActualPid`: the process that serves an element. The public `AXUIElementGetPid`
  /// names the app that fronts a proxied element; a save panel's content is served by another process
  /// and reported as the app's own. Not in the SDK, so looked up at run time, with the public call
  /// standing in where it is missing.
  private static let actualPid: (@convention(c) (AXUIElement, UnsafeMutablePointer<pid_t>) -> AXError)? = dlsym(rtldDefault, "_AXUIElementGetActualPid").map {
    unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<pid_t>) -> AXError).self)
  }

  static func servingProcess(_ element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    if let actualPid, actualPid(element, &pid) == .success { return pid }
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
  }

  /// The first element in the chain of `element` and what it is in that a running application which has
  /// finished launching serves, with that application: nil when there is none, as in a tree no
  /// application fronts. An application is identified by its activation policy alone, background
  /// services included, as Codex's `ProcessType.containingElement`.
  static func served(byRunning element: AXUIElement, depth: Int = 300) -> (element: AXUIElement, pid: pid_t)? {
    var current = element
    var steps = 0
    while steps < depth {
      steps += 1
      AXUIElementSetMessagingTimeout(current, 1.0)
      if let pid = servingProcess(current), let running = NSRunningApplication(processIdentifier: pid), running.isFinishedLaunching {
        return (current, pid)
      }
      guard let above = parent(of: current) else { return nil }
      current = above
    }
    return nil
  }

  /// Where events for `element` go when another application serves it, as the content of an open or save
  /// panel: that application's process, and the window that hosts the content. Codex's
  /// `outOfProcessTargetWindow`: the nearest element a running application serves is the target, unless
  /// it is `app`'s own; the window is the first window or sheet from that element up, itself included.
  /// Nil in every other case.
  static func outOfProcessWindow(of element: AXUIElement, app: pid_t, depth: Int = 300) -> (pid: pid_t, window: CGWindowID)? {
    guard let (servedBy, serving) = served(byRunning: element, depth: depth), serving != app else { return nil }
    var current = servedBy
    var steps = 0
    while steps < depth {
      steps += 1
      AXUIElementSetMessagingTimeout(current, 1.0)
      if let role = copyAttribute(current, "AXRole").value as? String, role == "AXWindow" || role == "AXSheet" {
        return windowNumber(of: current).map { (serving, $0) }
      }
      guard let above = parent(of: current) else { return nil }
      current = above
    }
    return nil
  }

  /// The element in a value; nil when the value is anything else or missing.
  private static func elementOf(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(value, to: AXUIElement.self)
  }

  static func copyAttribute(_ element: AXUIElement, _ name: String) -> (value: CFTypeRef?, error: AXError) {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return (value, error)
  }

  static func childCount(_ element: AXUIElement) -> Int? {
    var count = 0
    guard AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) == .success else { return nil }
    return count
  }

  /// Children starting at `offset`, or the error that stopped the read. An element without
  /// children reads as empty; one that does not answer in time fails with `cannotComplete`.
  static func children(_ element: AXUIElement, offset: Int, limit: Int) -> (fetched: [AXUIElement]?, error: AXError) {
    guard limit > 0 else { return ([], .success) }
    var value: CFArray?
    let status = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, offset, limit, &value)
    return (status == .success ? (value as? [AXUIElement]) ?? [] : nil, status)
  }

  /// Whether a failed request means the app did not answer in time. What such a request was to
  /// read is unknown, not absent, and asking again may well succeed.
  static func timedOut(_ error: AXError) -> Bool { error == .cannotComplete }

  /// Whether children that could not be read leave an element incomplete: the app did not answer,
  /// or the element says it has children it would not give.
  static func childrenMissing(_ error: AXError, of element: AXUIElement) -> Bool {
    timedOut(error) || (childCount(element) ?? 0) > 0
  }

  static func child(_ element: AXUIElement, index: Int) -> AXUIElement? {
    guard index >= 0, let found = children(element, offset: index, limit: 1).fetched else { return nil }
    return found.first
  }

  static func rect(_ position: Any?, _ size: Any?) -> CGRect? {
    guard let position, let size,
      CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
      CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID()
    else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
      AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
      point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite
    else { return nil }
    return CGRect(origin: point, size: dimensions)
  }

  static func frame(_ element: AXUIElement) -> CGRect? {
    rect(copyAttribute(element, "AXPosition").value, copyAttribute(element, "AXSize").value)
  }

  static func rect(of element: AXUIElement) -> CGRect? { frame(element) }

  /// Roles and subroles identifying floating menus, popovers, and sheets that may live outside
  /// a window's normal AX tree (or inside a compact control whose children are pruned).
  private static let overlayRoles: Set<String> = ["AXMenu", "AXPopover", "AXSheet"]
  private static let overlaySubroles: Set<String> = ["AXMenu", "AXPopover"]

  private static func isOverlayElement(_ element: AXUIElement) -> Bool {
    AXUIElementSetMessagingTimeout(element, 0.4)
    if let role = copyAttribute(element, "AXRole").value as? String, overlayRoles.contains(role) {
      return true
    }
    if let subrole = copyAttribute(element, "AXSubrole").value as? String, overlaySubroles.contains(subrole) {
      return true
    }
    return false
  }

  private static func isVisibleOverlay(_ element: AXUIElement) -> Bool {
    if let f = frame(element), f.width > 0, f.height > 0 { return true }
    guard (childCount(element) ?? 0) > 0,
          let sample = children(element, offset: 0, limit: 6).fetched
    else { return false }
    return sample.contains { child in
      guard let f = frame(child) else { return false }
      return f.width > 0 && f.height > 0
    }
  }

  /// Discovers currently open `AXMenu`, `AXPopover`, and `AXSheet` roots owned by `appElement`
  /// that are not already direct non-menu children of `window`, deduplicated by `CFEqual`.
  static func openMenuAndPopoverElements(of appElement: AXUIElement, window: AXUIElement?) -> [AXUIElement] {
    AXUIElementSetMessagingTimeout(appElement, 0.5)
    var found: [AXUIElement] = []
    let windowDirectChildren: [AXUIElement] = window.flatMap { children($0, offset: 0, limit: 64).fetched } ?? []

    func isDirectNonMenuChildOfWindow(_ candidate: AXUIElement) -> Bool {
      guard window != nil else { return false }
      let role = copyAttribute(candidate, "AXRole").value as? String
      if role == "AXMenu" { return false }
      return windowDirectChildren.contains { CFEqual($0, candidate) }
    }

    func appendUnique(_ candidate: AXUIElement) {
      if let window, CFEqual(candidate, window) { return }
      if isDirectNonMenuChildOfWindow(candidate) { return }
      if found.contains(where: { CFEqual($0, candidate) }) { return }
      found.append(candidate)
    }

    // 1. Walk up from AXFocusedUIElement to catch open popup menus, context menus, sheets, and popovers.
    if let focused = elementOf(copyAttribute(appElement, "AXFocusedUIElement").value) {
      var current: AXUIElement? = focused
      var outermostOverlay: AXUIElement?
      var steps = 0
      while let el = current, steps < 24 {
        steps += 1
        AXUIElementSetMessagingTimeout(el, 0.3)
        let role = copyAttribute(el, "AXRole").value as? String
        let subrole = copyAttribute(el, "AXSubrole").value as? String
        if role == "AXApplication" || role == "AXMenuBar" { break }
        let matches = (role.map { overlayRoles.contains($0) } == true)
          || (subrole.map { overlaySubroles.contains($0) } == true)
        if matches {
          outermostOverlay = el
        } else if role == "AXWindow" {
          break
        }
        current = parent(of: el)
      }
      if let outermostOverlay, isVisibleOverlay(outermostOverlay) {
        appendUnique(outermostOverlay)
      }
    }

    // 2. Inspect AXWindows for open popover/menu/sheet windows (or non-standard wrapper windows hosting a menu).
    if let windows = copyAttribute(appElement, "AXWindows").value as? [AXUIElement] {
      for w in windows.prefix(32) {
        if let window, CFEqual(w, window) { continue }
        AXUIElementSetMessagingTimeout(w, 0.3)
        if isOverlayElement(w), isVisibleOverlay(w) {
          appendUnique(w)
          continue
        }
        let subrole = copyAttribute(w, "AXSubrole").value as? String
        if subrole != "AXStandardWindow", let kids = children(w, offset: 0, limit: 8).fetched {
          for kid in kids where isOverlayElement(kid) && isVisibleOverlay(kid) {
            appendUnique(kid)
          }
        }
      }
    }

    // 3. Inspect direct AXChildren of appElement for floating AXMenu / AXPopover / AXSheet roots.
    if let appChildren = children(appElement, offset: 0, limit: 64).fetched {
      for child in appChildren {
        if let window, CFEqual(child, window) { continue }
        if isOverlayElement(child), isVisibleOverlay(child) {
          appendUnique(child)
        }
      }
    }

    // 4. Check selected AXMenuBarItem for an open menu bar menu (when app is backgrounded).
    if let menuBar = elementOf(copyAttribute(appElement, "AXMenuBar").value),
       let items = children(menuBar, offset: 0, limit: 32).fetched
    {
      for item in items {
        AXUIElementSetMessagingTimeout(item, 0.25)
        guard flagValue(copyAttribute(item, "AXSelected").value) == true,
              let menuKids = children(item, offset: 0, limit: 4).fetched
        else { continue }
        for menu in menuKids where isOverlayElement(menu) && isVisibleOverlay(menu) {
          appendUnique(menu)
        }
      }
    }

    return found
  }

  /// Walks any currently open `AXMenu`, `AXPopover`, or `AXSheet` trees belonging to `appElement`
  /// with a capped node/time budget so menus and popovers appear in `TextRenderer.render` output.
  /// Each returned tree carries a negative-prefixed root path (`[-1 - i, ...]`) so it never collides
  /// with paths from `window` and can be resolved back by `Resolver.resolve`.
  static func openMenusAndPopovers(of appElement: AXUIElement, window: AXUIElement?, limits: LimitsConfig) -> [AxNode] {
    let elements = openMenuAndPopoverElements(of: appElement, window: window)
    guard !elements.isEmpty else { return [] }
    var capped = limits
    capped.maxNodes = min(limits.maxNodes, 400)
    capped.maxChildren = min(limits.maxChildren, 150)
    capped.maxDepth = min(limits.maxDepth, 16)
    return elements.enumerated().map { idx, element in
      walk(root: element, initialPath: [-1 - idx], limits: capped, timeout: 1.5)
    }
  }

  private static func isCleanlyVisible(_ element: AXUIElement, in container: CGRect) -> Bool {
    guard let bounds = frame(element), bounds.width > 0, bounds.height > 0 else { return false }
    let intersection = bounds.intersection(container)
    guard !intersection.isNull, !intersection.isEmpty else { return false }
    let minW = min(bounds.width * 0.5, 4.0)
    let minH = min(bounds.height * 0.5, 4.0)
    return intersection.width >= minW && intersection.height >= minH
  }

  private static func trySetScrollToVisibleAttribute(_ element: AXUIElement) -> Bool {
    var settable: DarwinBoolean = false
    guard AXUIElementIsAttributeSettable(element, "AXScrollToVisible" as CFString, &settable) == .success,
          settable.boolValue
    else { return false }
    return AXUIElementSetAttributeValue(element, "AXScrollToVisible" as CFString, kCFBooleanTrue) == .success
  }

  private static func pollUntilVisible(_ element: AXUIElement, in container: CGRect, deadline: Date) -> Bool {
    if isCleanlyVisible(element, in: container) { return true }
    while Date() < deadline {
      Thread.sleep(forTimeInterval: 0.025)
      if isCleanlyVisible(element, in: container) { return true }
    }
    return isCleanlyVisible(element, in: container)
  }

  /// Attempts to scroll `element` into view via `AXScrollToVisible` (action and settable attribute)
  /// and ancestor `AXScrollArea`/`AXGroup`/`AXCell` scrolling (`AXScrollToShowDescendant` /
  /// `AXScrollToVisible`, up to 8 levels). When `containerFrame` is supplied, polls every 25ms
  /// (up to 400ms total) until `element`'s frame intersects `containerFrame` cleanly.
  static func scrollToVisible(_ element: AXUIElement, containerFrame: Rect? = nil) -> Bool {
    AXUIElementSetMessagingTimeout(element, 1.0)
    let container = containerFrame?.cgRect
    if let container, isCleanlyVisible(element, in: container) {
      return true
    }

    let deadline = Date().addingTimeInterval(0.4)
    var attemptedScroll = false

    if AXUIElementPerformAction(element, "AXScrollToVisible" as CFString) == .success {
      attemptedScroll = true
    } else if trySetScrollToVisibleAttribute(element) {
      attemptedScroll = true
    }

    if let container {
      if attemptedScroll {
        let quickDeadline = min(deadline, Date().addingTimeInterval(0.15))
        if pollUntilVisible(element, in: container, deadline: quickDeadline) { return true }
      }
    } else if attemptedScroll {
      return true
    }

    let scrollAncestorRoles: Set<String> = ["AXScrollArea", "AXGroup", "AXCell"]
    var current = element
    for _ in 0..<8 {
      guard let ancestor = parent(of: current) else { break }
      AXUIElementSetMessagingTimeout(ancestor, 1.0)
      if let role = copyAttribute(ancestor, "AXRole").value as? String, scrollAncestorRoles.contains(role) {
        var ancestorScrolled = false
        if AXUIElementSetAttributeValue(ancestor, "AXScrollToShowDescendant" as CFString, element) == .success {
          ancestorScrolled = true
        } else if AXUIElementPerformAction(ancestor, "AXScrollToShowDescendant" as CFString) == .success {
          ancestorScrolled = true
        } else if AXUIElementPerformAction(ancestor, "AXScrollToVisible" as CFString) == .success {
          ancestorScrolled = true
        } else if trySetScrollToVisibleAttribute(ancestor) {
          ancestorScrolled = true
        }
        if ancestorScrolled {
          attemptedScroll = true
          if let container {
            if pollUntilVisible(element, in: container, deadline: deadline) { return true }
          } else {
            return true
          }
        }
      }
      current = ancestor
    }

    if let container {
      if attemptedScroll {
        return pollUntilVisible(element, in: container, deadline: deadline)
      }
      return isCleanlyVisible(element, in: container)
    }
    return attemptedScroll
  }

  static func scrollToVisible(_ element: AXUIElement, containerFrame: CGRect) -> Bool {
    scrollToVisible(element, containerFrame: Rect(containerFrame))
  }

  private static func hitMatches(_ hit: AXUIElement, target: AXUIElement) -> Bool {
    if CFEqual(hit, target) { return true }
    // Check whether `hit` is a descendant of `target`.
    var current: AXUIElement? = hit
    for _ in 0..<16 {
      guard let next = current.flatMap(parent(of:)) else { break }
      if CFEqual(next, target) { return true }
      current = next
    }
    // Check whether `hit` is an ancestor of `target` (e.g. control wrapping a label).
    current = target
    for _ in 0..<16 {
      guard let next = current.flatMap(parent(of:)) else { break }
      if CFEqual(next, hit) { return true }
      current = next
    }
    return false
  }

  /// Finds a verified clickable screen point inside `visible` for `element` by hit-testing
  /// `appElement` at the center first, then a 3×3 inset grid (25%, 50%, 75%). Falls back to the
  /// center of `visible` when no grid point hit-tests to `element` or its immediate lineage.
  static func clickablePoint(for element: AXUIElement, in appElement: AXUIElement, clippedTo visible: Rect) -> CGPoint? {
    guard visible.x.isFinite, visible.y.isFinite, visible.width.isFinite, visible.height.isFinite,
          visible.width > 0, visible.height > 0
    else { return nil }
    let rect = visible.cgRect
    let center = CGPoint(x: rect.midX, y: rect.midY)
    if let hit = self.element(at: center, in: appElement), hitMatches(hit, target: element) {
      return center
    }
    let fractions: [CGFloat] = [0.25, 0.5, 0.75]
    for fy in fractions {
      for fx in fractions {
        if fx == 0.5 && fy == 0.5 { continue }
        let candidate = CGPoint(x: rect.minX + rect.width * fx, y: rect.minY + rect.height * fy)
        if let hit = self.element(at: candidate, in: appElement), hitMatches(hit, target: element) {
          return candidate
        }
      }
    }
    return center
  }

  static func clickablePoint(for element: AXUIElement, in appElement: AXUIElement, clippedTo visible: CGRect) -> CGPoint? {
    clickablePoint(for: element, in: appElement, clippedTo: Rect(visible))
  }

  private static let settleNotifications: [String] = [
    kAXTitleChangedNotification,
    kAXLayoutChangedNotification,
    kAXFocusedWindowChangedNotification,
    kAXFocusedUIElementChangedNotification,
    kAXMenuOpenedNotification,
    kAXSheetCreatedNotification,
    kAXWindowCreatedNotification,
    kAXCreatedNotification,
    kAXUIElementDestroyedNotification,
    kAXValueChangedNotification,
    "AXElementBusyChanged",
  ]

  private final class SettleObserverState {
    var lastEventUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    var eventCount = 0
  }

  @MainActor
  private static func pumpMainRunLoop(_ seconds: CFTimeInterval) {
    _ = CFRunLoopRunInMode(.defaultMode, seconds, false)
  }

  /// Event-driven UI settle wait modeled on Codex's `waitForUIToSettle`: attaches a temporary
  /// `AXObserver` on `pid` for 11 accessibility mutation notifications, debouncing until
  /// `quietSeconds` elapse without new events (and no visible busy indicator), bounded by
  /// `maxSeconds` / `busyMaxSeconds`. Falls back to `quickFingerprint` + `hasBusyIndicator`
  /// polling if `AXObserverCreate` fails or registers zero notifications.
  @MainActor
  static func waitForSettle(
    pid: pid_t,
    root: AXUIElement,
    quietSeconds: Double = 0.12,
    maxSeconds: Double = 1.0,
    busyMaxSeconds: Double = 2.5
  ) async {
    let quiet = max(0.02, quietSeconds)
    let normalMax = max(quiet, maxSeconds)
    let busyMax = max(normalMax, busyMaxSeconds)

    let state = SettleObserverState()
    let callback: AXObserverCallback = { _, _, _, refcon in
      guard let refcon else { return }
      let box = Unmanaged<SettleObserverState>.fromOpaque(refcon).takeUnretainedValue()
      box.lastEventUptime = ProcessInfo.processInfo.systemUptime
      box.eventCount += 1
    }

    var observer: AXObserver?
    let created = AXObserverCreate(pid, callback, &observer)
    if created == .success, let observer {
      let appElement = application(pid)
      let refcon = Unmanaged.passUnretained(state).toOpaque()
      var registered: [String] = []
      for name in settleNotifications {
        let status = AXObserverAddNotification(observer, appElement, name as CFString, refcon)
        if status == .success || status == .notificationAlreadyRegistered {
          registered.append(name)
        }
      }
      if !registered.isEmpty {
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        defer {
          for name in registered {
            AXObserverRemoveNotification(observer, appElement, name as CFString)
          }
          CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }

        let start = ProcessInfo.processInfo.systemUptime
        state.lastEventUptime = start
        var lastBusyCheck: TimeInterval = 0

        while !Task.isCancelled {
          pumpMainRunLoop(0.02)
          try? await Task.sleep(nanoseconds: 10_000_000)
          let now = ProcessInfo.processInfo.systemUptime
          let elapsed = now - start
          if elapsed >= busyMax { break }
          let sinceLastEvent = now - state.lastEventUptime
          if sinceLastEvent >= quiet || elapsed >= normalMax {
            if now - lastBusyCheck >= 0.08 || lastBusyCheck == 0 {
              lastBusyCheck = now
              if !hasBusyIndicator(in: root) { break }
            }
          }
        }
        withExtendedLifetime(state) {}
        return
      }
    }

    // Fallback when AXObserver could not be installed: bounded fingerprint + busy-indicator polling.
    let start = ProcessInfo.processInfo.systemUptime
    var previous = quickFingerprint(of: root)
    var stableMatches = 0
    let stepNs = UInt64(max(0.05, quiet) * 1_000_000_000)
    while !Task.isCancelled {
      if ProcessInfo.processInfo.systemUptime - start >= busyMax { break }
      try? await Task.sleep(nanoseconds: stepNs)
      let current = quickFingerprint(of: root)
      if current == previous {
        stableMatches += 1
      } else {
        stableMatches = 0
        previous = current
      }
      let elapsed = ProcessInfo.processInfo.systemUptime - start
      let busy = hasBusyIndicator(in: root)
      if !busy && stableMatches >= 1 { break }
      if !busy && elapsed >= normalMax { break }
    }
  }

  /// Bounded BFS checking whether `root` currently contains a visible `AXProgressIndicator` or
  /// `AXBusyIndicator`.
  static func hasBusyIndicator(in root: AXUIElement, maxNodes: Int = 200) -> Bool {
    guard maxNodes > 0 else { return false }
    var queue: [AXUIElement] = [root]
    var head = 0
    var visited = 0
    let deadline = Date().addingTimeInterval(0.4)
    while head < queue.count, visited < maxNodes, Date() < deadline {
      let current = queue[head]
      head += 1
      visited += 1
      AXUIElementSetMessagingTimeout(current, 0.3)
      if let role = copyAttribute(current, "AXRole").value as? String,
         role == "AXProgressIndicator" || role == "AXBusyIndicator"
      {
        if let bounds = frame(current), bounds.width <= 0 || bounds.height <= 0 {
          continue
        }
        return true
      }
      let remaining = maxNodes - queue.count
      guard remaining > 0 else { continue }
      if let fetched = children(current, offset: 0, limit: min(32, remaining)).fetched {
        queue.append(contentsOf: fetched)
      }
    }
    return false
  }

  private static let fingerprintAttributes: CFArray = [
    "AXRole", "AXTitle", "AXValue", "AXEnabled", "AXFocused", "AXSelected",
  ] as CFArray

  /// Fast bounded structural and value hash of `root` used by settle-wait loops to detect when UI
  /// mutations have stopped.
  static func quickFingerprint(of root: AXUIElement, maxNodes: Int = 150) -> Int {
    guard maxNodes > 0 else { return 0 }
    var hash: UInt64 = 14_695_981_039_346_656_037  // FNV-1a 64-bit offset basis
    @inline(__always) func mix(_ byte: UInt8) {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    @inline(__always) func mixString(_ s: String) {
      for b in s.utf8 { mix(b) }
      mix(0x1F)
    }
    @inline(__always) func mixInt(_ n: Int) {
      var v = UInt64(bitPattern: Int64(n))
      for _ in 0..<8 {
        mix(UInt8(truncatingIfNeeded: v))
        v >>= 8
      }
    }

    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var head = 0
    var visited = 0
    let deadline = Date().addingTimeInterval(0.4)
    while head < queue.count, visited < maxNodes, Date() < deadline {
      let (current, depth) = queue[head]
      head += 1
      visited += 1
      mixInt(depth)
      AXUIElementSetMessagingTimeout(current, 0.3)
      var values: CFArray?
      if AXUIElementCopyMultipleAttributeValues(current, fingerprintAttributes, [], &values) == .success,
         let list = values as? [Any]
      {
        if let role = text(list, 0) { mixString(role) } else { mix(0) }
        if let title = text(list, 1) { mixString(title) } else { mix(0) }
        if list.count > 2, let val = valueText(list[2]) { mixString(val) } else { mix(0) }
        if let enabled = flag(list, 3) { mix(enabled ? 1 : 2) } else { mix(0) }
        if let focused = flag(list, 4) { mix(focused ? 1 : 2) } else { mix(0) }
        if let selected = flag(list, 5) { mix(selected ? 1 : 2) } else { mix(0) }
      }
      let count = childCount(current) ?? 0
      mixInt(count)
      let remaining = maxNodes - queue.count
      guard remaining > 0, count > 0 else { continue }
      if let fetched = children(current, offset: 0, limit: min(24, remaining)).fetched {
        for child in fetched {
          queue.append((child, depth + 1))
        }
      }
    }
    mixInt(visited)
    return Int(truncatingIfNeeded: hash)
  }

  private static func text(_ list: [Any], _ index: Int) -> String? {
    guard index < list.count, let value = list[index] as? String, !value.isEmpty else { return nil }
    return value
  }

  private static func valueText(_ raw: Any) -> String? {
    if let text = raw as? String { return nonEmpty(text) }
    if let number = raw as? NSNumber { return number.stringValue }
    return nil
  }

  private static func flagValue(_ raw: Any?) -> Bool? {
    guard let raw else { return nil }
    if let number = raw as? NSNumber { return number.boolValue }
    if let text = raw as? String {
      let lowered = text.lowercased()
      if ["1", "true", "yes"].contains(lowered) { return true }
      if ["0", "false", "no"].contains(lowered) { return false }
    }
    return nil
  }

  private static func flag(_ list: [Any], _ index: Int) -> Bool? {
    guard index < list.count else { return nil }
    return flagValue(list[index])
  }

  /// Attributes and frame of one element, in a single round trip.
  static func describe(_ element: AXUIElement, path: [Int]) -> AxNode {
    var node = AxNode(path: path)
    var values: CFArray?
    // No option means: return as many values as can be read; the rest come back as illegal-type placeholders.
    let status = AXUIElementCopyMultipleAttributeValues(element, attributeNames as CFArray, [], &values)
    let list: [Any] = status == .success ? (values as? [Any]) ?? [] : []
    if !list.isEmpty {
      node.role = normalizeRole(text(list, 0))
      node.subrole = text(list, 1)
      node.identifier = text(list, 2)
      node.title = text(list, 3)
      node.value = list.count > 4 ? valueText(list[4]) : nil
      node.help = text(list, 5)
      node.enabled = flag(list, 6)
      node.focused = flag(list, 7)
      node.selected = flag(list, 8)
      node.expanded = flag(list, 9)
      node.frame = list.count > 11 ? rect(list[10], list[11]) : nil
      node.description = text(list, 12)
    } else if status == .attributeUnsupported || status == .notImplemented {
      node.role = normalizeRole(copyAttribute(element, "AXRole").value as? String)
      node.subrole = nonEmpty(copyAttribute(element, "AXSubrole").value as? String)
      node.identifier = nonEmpty(copyAttribute(element, "AXIdentifier").value as? String)
      node.title = nonEmpty(copyAttribute(element, "AXTitle").value as? String)
      if let raw = copyAttribute(element, "AXValue").value { node.value = valueText(raw) }
      node.help = nonEmpty(copyAttribute(element, "AXHelp").value as? String)
      node.enabled = flagValue(copyAttribute(element, "AXEnabled").value)
      node.focused = flagValue(copyAttribute(element, "AXFocused").value)
      node.selected = flagValue(copyAttribute(element, "AXSelected").value)
      node.expanded = flagValue(copyAttribute(element, "AXExpanded").value)
      node.frame = frame(element)
      node.description = nonEmpty(copyAttribute(element, "AXDescription").value as? String)
    }
    return node
  }

  static func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return (names as? [String]) ?? []
  }

  /// One element with everything FreeSky renders or acts on.
  static func read(_ element: AXUIElement, path: [Int]) -> AxNode {
    var node = describe(element, path: path)
    node.actions = actions(element)
    return node
  }

  static let defaultWalkTimeout: TimeInterval = 6.0

  static func walk(root: AXUIElement, limits: LimitsConfig, timeout: TimeInterval = defaultWalkTimeout) -> AxNode {
    walk(root: root, initialPath: [], limits: limits, timeout: timeout)
  }

  static func walk(root: AXUIElement, initialPath: [Int], limits: LimitsConfig, timeout: TimeInterval = defaultWalkTimeout) -> AxNode {
    var budget = max(1, limits.maxNodes)
    let deadline = Date().addingTimeInterval(max(0.5, timeout))
    return descend(root, path: initialPath, depth: 0, limits: limits, budget: &budget, deadline: deadline) ?? AxNode(path: initialPath)
  }

  private static func descend(
    _ element: AXUIElement, path: [Int], depth: Int, limits: LimitsConfig, budget: inout Int, deadline: Date
  ) -> AxNode? {
    guard budget > 0 else { return nil }
    if depth > 0 && Date() >= deadline { return nil }
    budget -= 1
    var node = describe(element, path: path)
    // Action names cost a round trip each; only elements that can end up on a line need them.
    if TextRenderer.mayRender(node) { node.actions = actions(element) }
    if Date() >= deadline {
      node.childrenTruncated = (childCount(element) ?? 1) > 0
      return node
    }
    guard depth < limits.maxDepth, budget > 0 else {
      node.childrenTruncated = (childCount(element) ?? 0) > 0
      return node
    }
    let limit = min(limits.maxChildren, budget)
    let read = Ax.children(element, offset: 0, limit: limit)
    guard let fetched = read.fetched else {
      // Unreadable children make a leaf, marked as a cut when that leaves something out.
      node.childrenTruncated = childrenMissing(read.error, of: element)
      return node
    }
    if fetched.count == limit, (childCount(element) ?? limit) > limit {
      node.childrenTruncated = true
    }
    for (offset, childElement) in fetched.enumerated() {
      if let child = descend(childElement, path: path + [offset], depth: depth + 1, limits: limits, budget: &budget, deadline: deadline) {
        node.children.append(child)
      } else {
        node.childrenTruncated = true
        if budget <= 0 || Date() >= deadline { break }
      }
    }
    return node
  }

  static func normalizeRole(_ raw: String?) -> String {
    guard var role = raw, !role.isEmpty else { return "" }
    if role.hasPrefix("AX") { role.removeFirst(2) }
    let lowered = role.lowercased()
    switch lowered {
    case "pushbutton", "button": return "button"
    case "statictext", "label", "heading", "caption", "description": return "text"
    case "textfield": return "textfield"
    case "textarea", "textview": return "textarea"
    case "popupbutton": return "popup"
    case "radiobutton": return "radio"
    case "image", "icon": return "image"
    default: return lowered.replacingOccurrences(of: " ", with: "")
    }
  }

  /// What makes an element "the same one" between two observations. Position
  /// and value are left out because scrolling and typing change them.
  static func signature(role: String, identifier: String?, title: String?, description: String? = nil, help: String?) -> String {
    [role, identifier ?? "", title ?? "", description ?? "", help ?? ""].joined(separator: "\u{1F}")
  }

  static func signature(_ node: AxNode) -> String {
    signature(role: node.role, identifier: node.identifier, title: node.title, description: node.description, help: node.help)
  }
}
