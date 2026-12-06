import AppKit
import ApplicationServices
import CoreGraphics

/// Low-level SkyLight / CoreGraphics SPI bindings used for global WindowServer update freezing,
/// continuous window-order change notifications (event 808), Dock attention suppression, and
/// fast single-window owner lookups. Every private symbol is resolved lazily and fails gracefully
/// if unavailable on a future macOS build.
enum WindowServerSPI {
  private typealias MainConnectionIDFn = @convention(c) () -> Int32
  private typealias DisableUpdateFn = @convention(c) (Int32) -> Int32
  private typealias ReenableUpdateFn = @convention(c) (Int32) -> Int32
  private typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void
  private typealias RegisterNotifyFn = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
  private typealias RemoveNotifyFn = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
  private typealias RequestWindowNotificationsFn = @convention(c) (Int32, UnsafePointer<CGWindowID>?, Int32) -> Int32
  private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> Int32
  private typealias SetDesiresAttentionFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, Bool) -> Int32

  /// SkyLight event ID for window z-order changes (`kCGSEventWindowOrderChanged`), matching Codex's `WindowOrderingObserver`.
  static let windowOrderChangedEvent: UInt32 = 808

  private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
  private static let skyLightHandle: UnsafeMutableRawPointer? = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
  private static let hiServicesHandle: UnsafeMutableRawPointer? = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY)

  private static func lookup(_ name: String, in handle: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    dlsym(rtldDefault, name) ?? handle.flatMap { dlsym($0, name) }
  }

  private static let mainConnectionIDFn: MainConnectionIDFn? =
    (lookup("CGSMainConnectionID", in: skyLightHandle) ?? lookup("SLSMainConnectionID", in: skyLightHandle))
      .map { unsafeBitCast($0, to: MainConnectionIDFn.self) }

  private static let disableUpdateFn: DisableUpdateFn? =
    (lookup("CGSDisableUpdate", in: skyLightHandle) ?? lookup("SLSDisableUpdate", in: skyLightHandle))
      .map { unsafeBitCast($0, to: DisableUpdateFn.self) }

  private static let reenableUpdateFn: ReenableUpdateFn? =
    (lookup("CGSReenableUpdate", in: skyLightHandle) ?? lookup("SLSReenableUpdate", in: skyLightHandle))
      .map { unsafeBitCast($0, to: ReenableUpdateFn.self) }

  private static let registerNotifyFn: RegisterNotifyFn? =
    (lookup("SLSRegisterConnectionNotifyProc", in: skyLightHandle) ?? lookup("CGSRegisterConnectionNotifyProc", in: skyLightHandle))
      .map { unsafeBitCast($0, to: RegisterNotifyFn.self) }

  private static let removeNotifyFn: RemoveNotifyFn? =
    (lookup("SLSRemoveConnectionNotifyProc", in: skyLightHandle) ?? lookup("CGSRemoveConnectionNotifyProc", in: skyLightHandle))
      .map { unsafeBitCast($0, to: RemoveNotifyFn.self) }

  private static let requestWindowNotificationsFn: RequestWindowNotificationsFn? =
    lookup("SLSRequestNotificationsForWindows", in: skyLightHandle)
      .map { unsafeBitCast($0, to: RequestWindowNotificationsFn.self) }

  private static let getProcessForPIDFn: GetProcessForPIDFn? =
    lookup("GetProcessForPID", in: hiServicesHandle)
      .map { unsafeBitCast($0, to: GetProcessForPIDFn.self) }

  private static let setDesiresAttentionFn: SetDesiresAttentionFn? =
    (lookup("CPSSetApplicationDesiresAttention", in: skyLightHandle) ?? lookup("CPSSetApplicationDesiresAttention", in: hiServicesHandle))
      .map { unsafeBitCast($0, to: SetDesiresAttentionFn.self) }

  static func mainConnectionID() -> Int32 {
    mainConnectionIDFn?() ?? 0
  }

  /// Thread-safe one-shot guard ensuring `CGSReenableUpdate` is called at most once and never missed.
  private final class FreezeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private let cid: Int32
    private var active = true

    init(cid: Int32) { self.cid = cid }

    func reenable() {
      lock.lock()
      let shouldReenable = active
      active = false
      lock.unlock()
      if shouldReenable {
        _ = WindowServerSPI.reenableUpdateFn?(cid)
      }
    }
  }

  /// Freezes WindowServer compositing (`CGSDisableUpdate`) for the duration of `body` and
  /// guarantees `CGSReenableUpdate` runs on exit or after `maxDuration` seconds, preventing
  /// transient window flashes during synthetic activation and `AXRaise`.
  static func withFrozenUpdates<T>(maxDuration: TimeInterval = 0.5, _ body: () async throws -> T) async rethrows -> T {
    guard let disable = disableUpdateFn, reenableUpdateFn != nil else {
      return try await body()
    }
    let cid = mainConnectionID()
    guard cid != 0, disable(cid) == 0 else {
      return try await body()
    }
    let guardToken = FreezeGuard(cid: cid)
    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + max(0.05, min(maxDuration, 0.85))) {
      guardToken.reenable()
    }
    defer { guardToken.reenable() }
    return try await body()
  }

  /// Suppresses Dock bounce / attention-seeking for `pid` when available.
  static func suppressAttention(for pid: pid_t) {
    guard let getPSN = getProcessForPIDFn, let setAttention = setDesiresAttentionFn else { return }
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
    guard getPSN(pid, &psn) == 0 else { return }
    _ = setAttention(&psn, false)
  }

  /// Fast O(1) owner PID lookup for a specific `CGWindowID`.
  static func windowOwner(for windowId: CGWindowID) -> pid_t? {
    guard windowId != 0,
          let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
          let first = list.first,
          let owner = (first[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    else { return nil }
    return owner
  }

  /// Returns `pid`'s focused window, falling back to `AXMainWindow` when `AXFocusedWindow` is absent.
  static func frontmostWindowElement(of pid: pid_t) -> AXUIElement? {
    if let focused = Ax.focusedWindow(of: pid) { return focused }
    guard let value = Ax.copyAttribute(Ax.application(pid), "AXMainWindow").value,
          CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return unsafeBitCast(value, to: AXUIElement.self)
  }

  /// Returns all current on-screen window IDs owned by `pid`.
  static func windowIDs(for pid: pid_t) -> [CGWindowID] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
      return []
    }
    return list.compactMap { entry in
      guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            owner == pid,
            let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value
      else { return nil }
      return number
    }
  }

  // MARK: - SkyLight Event 808 Window-Order Observer Registry

  private struct OrderEntry {
    var pid: pid_t
    var windows: Set<CGWindowID>
    var handler: @Sendable () -> Void
  }

  private static let orderLock = NSLock()
  private static var nextOrderToken: UInt64 = 1
  private static var orderEntries: [UInt64: OrderEntry] = [:]
  private static var orderNotifyRegistered = false

  private static let orderNotifyCallback: NotifyProc = { event, data, dataLength, _, _ in
    guard event == WindowServerSPI.windowOrderChangedEvent else { return }
    var changedWindow: CGWindowID?
    if let data, dataLength >= MemoryLayout<CGWindowID>.size {
      changedWindow = data.load(as: CGWindowID.self)
    }
    var handlers: [@Sendable () -> Void] = []
    orderLock.lock()
    for entry in orderEntries.values {
      if let wid = changedWindow {
        if entry.windows.contains(wid) || entry.windows.isEmpty {
          handlers.append(entry.handler)
        }
      } else {
        handlers.append(entry.handler)
      }
    }
    orderLock.unlock()
    for handler in handlers { handler() }
  }

  private static func syncObservedWindowsLocked(cid: Int32) {
    guard let request = requestWindowNotificationsFn else { return }
    let merged = Array(orderEntries.values.reduce(into: Set<CGWindowID>()) { $0.formUnion($1.windows) })
    if merged.isEmpty {
      _ = request(cid, nil, 0)
    } else {
      merged.withUnsafeBufferPointer { buf in
        _ = request(cid, buf.baseAddress, Int32(buf.count))
      }
    }
  }

  /// Registers a SkyLight event-808 callback for `windows` of `pid`. Returns a token (0 if unavailable).
  static func registerWindowOrdering(pid: pid_t, windows: [CGWindowID], handler: @escaping @Sendable () -> Void) -> UInt64 {
    guard let register = registerNotifyFn else { return 0 }
    let cid = mainConnectionID()
    guard cid != 0 else { return 0 }
    orderLock.lock()
    defer { orderLock.unlock() }
    if !orderNotifyRegistered {
      guard register(cid, orderNotifyCallback, windowOrderChangedEvent, nil) == 0 else { return 0 }
      orderNotifyRegistered = true
    }
    let token = nextOrderToken
    nextOrderToken += 1
    orderEntries[token] = OrderEntry(pid: pid, windows: Set(windows), handler: handler)
    syncObservedWindowsLocked(cid: cid)
    return token
  }

  static func updateWindowOrdering(token: UInt64, windows: [CGWindowID]) {
    guard token != 0 else { return }
    let cid = mainConnectionID()
    guard cid != 0 else { return }
    orderLock.lock()
    defer { orderLock.unlock() }
    guard var entry = orderEntries[token] else { return }
    entry.windows = Set(windows)
    orderEntries[token] = entry
    syncObservedWindowsLocked(cid: cid)
  }

  static func unregisterWindowOrdering(token: UInt64) {
    guard token != 0 else { return }
    let cid = mainConnectionID()
    orderLock.lock()
    defer { orderLock.unlock() }
    orderEntries.removeValue(forKey: token)
    if cid != 0 {
      syncObservedWindowsLocked(cid: cid)
      if orderEntries.isEmpty, orderNotifyRegistered {
        _ = removeNotifyFn?(cid, orderNotifyCallback, windowOrderChangedEvent, nil)
        orderNotifyRegistered = false
      }
    }
  }
}

/// Continuous background z-order guard matching Codex's `WindowOrderingObserver`.
/// Listens for SkyLight window-order changes (event `808`) on the target app's windows AND
/// `AXObserver` window/sheet/menu notifications on `pid`. Whenever a background target window
/// pops above the user's frontmost app's focused window, immediately calls `AXRaise` on the
/// user's focused window and suppresses Dock attention bounce.
@MainActor
final class WindowOrderingObserver {
  private final class AXBox {
    weak var observer: WindowOrderingObserver?
    init(observer: WindowOrderingObserver) { self.observer = observer }
  }

  private final class Coalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled = false

    func claim() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if scheduled { return false }
      scheduled = true
      return true
    }

    func finish() {
      lock.lock()
      scheduled = false
      lock.unlock()
    }
  }

  let pid: pid_t
  private let onMenuOpened: (() -> Void)?
  private let onMenuClosed: (() -> Void)?
  private var slsToken: UInt64 = 0
  private var axObserver: AXObserver?
  private var axSource: CFRunLoopSource?
  private var axBox: Unmanaged<AXBox>?
  private let coalescer = Coalescer()
  private var lastRaiseUptime: Double = 0
  private(set) var isRunning = false

  init(pid: pid_t, onMenuOpened: (() -> Void)? = nil, onMenuClosed: (() -> Void)? = nil) {
    self.pid = pid
    self.onMenuOpened = onMenuOpened
    self.onMenuClosed = onMenuClosed
  }

  func start() {
    guard !isRunning else {
      refreshObservedWindows()
      return
    }
    isRunning = true
    let initialWindows = WindowServerSPI.windowIDs(for: pid)
    let coalescer = self.coalescer
    slsToken = WindowServerSPI.registerWindowOrdering(pid: pid, windows: initialWindows) { [weak self] in
      guard coalescer.claim() else { return }
      Task { @MainActor [weak self] in
        defer { coalescer.finish() }
        self?.handleWindowOrderEvent()
      }
    }
    startAXObserver()
  }

  func refreshObservedWindows() {
    guard slsToken != 0 else { return }
    WindowServerSPI.updateWindowOrdering(token: slsToken, windows: WindowServerSPI.windowIDs(for: pid))
  }

  func stop() {
    isRunning = false
    if slsToken != 0 {
      WindowServerSPI.unregisterWindowOrdering(token: slsToken)
      slsToken = 0
    }
    if let axSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), axSource, .commonModes)
      CFRunLoopSourceInvalidate(axSource)
      self.axSource = nil
    }
    axObserver = nil
    if let axBox {
      axBox.takeUnretainedValue().observer = nil
      axBox.release()
      self.axBox = nil
    }
  }

  deinit {
    if slsToken != 0 {
      WindowServerSPI.unregisterWindowOrdering(token: slsToken)
    }
    if let axSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), axSource, .commonModes)
      CFRunLoopSourceInvalidate(axSource)
    }
    if let axBox {
      axBox.takeUnretainedValue().observer = nil
      axBox.release()
    }
  }

  private func startAXObserver() {
    var created: AXObserver?
    guard AXObserverCreate(pid, WindowOrderingObserver.axCallback, &created) == .success, let observer = created else { return }
    let appElement = Ax.application(pid)
    let retained = Unmanaged.passRetained(AXBox(observer: self))
    let notifications = [
      kAXWindowCreatedNotification,
      kAXSheetCreatedNotification,
      "AXMenuOpened",
      "AXMenuClosed",
    ]
    var registeredAny = false
    for name in notifications {
      let status = AXObserverAddNotification(observer, appElement, name as CFString, retained.toOpaque())
      if status == .success || status == .notificationAlreadyRegistered {
        registeredAny = true
      }
    }
    guard registeredAny else {
      retained.release()
      return
    }
    let source = AXObserverGetRunLoopSource(observer)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    axObserver = observer
    axSource = source
    axBox = retained
  }

  private static let axCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let box = Unmanaged<AXBox>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    MainActor.assumeIsolated {
      box.observer?.handleAXNotification(name)
    }
  }

  private func handleAXNotification(_ name: String) {
    guard isRunning else { return }
    switch name {
    case kAXWindowCreatedNotification, kAXSheetCreatedNotification:
      refreshObservedWindows()
      ensureTargetStaysBehindFrontmost()
    case "AXMenuOpened":
      refreshObservedWindows()
      ensureTargetStaysBehindFrontmost()
      onMenuOpened?()
    case "AXMenuClosed":
      onMenuClosed?()
    default:
      break
    }
  }

  private func handleWindowOrderEvent() {
    guard isRunning else { return }
    ensureTargetStaysBehindFrontmost()
  }

  /// Ensures no window of `pid` sits above the user's frontmost app's focused window while `pid`
  /// is not genuinely the frontmost application.
  @discardableResult
  func ensureTargetStaysBehindFrontmost() -> Bool {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
    let frontPid = frontApp.processIdentifier
    guard frontPid != pid else { return false }
    WindowServerSPI.suppressAttention(for: pid)
    guard let frontWindow = WindowServerSPI.frontmostWindowElement(of: frontPid),
          let frontWindowId = Ax.windowNumber(of: frontWindow)
    else { return false }
    guard Settle.covered(Settle.onScreen(), user: frontWindowId, by: pid) else { return false }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastRaiseUptime >= 0.015 else { return false }
    lastRaiseUptime = now
    return AXUIElementPerformAction(frontWindow, "AXRaise" as CFString) == .success
  }
}

/// Thread-safe state shared with active per-PID menu-dismissal suppression mouse taps.
private final class MenuDismissalState: @unchecked Sendable {
  private let lock = NSLock()
  private var deadline: Date
  private var allowedPids: Set<pid_t>

  init(deadline: Date, allowedPids: Set<pid_t>) {
    self.deadline = deadline
    self.allowedPids = allowedPids
  }

  func extend(deadline: Date, adding pid: pid_t?) {
    lock.lock()
    if deadline > self.deadline { self.deadline = deadline }
    if let pid { allowedPids.insert(pid) }
    lock.unlock()
  }

  func snapshot() -> (deadline: Date, allowedPids: Set<pid_t>) {
    lock.lock()
    defer { lock.unlock() }
    return (deadline, allowedPids)
  }
}

/// What FreeSky told one app about being in front, kept for as long as the process that posts events
/// lives. It is Codex's `SyntheticAppFocusEnforcer`: an app that believes it is in front takes menu
/// shortcuts, and clicks on text views, as an app in front does, and it is never really brought there.
/// Three facts are kept, as Codex keeps them:
/// - `believesActive`: the app was told it became active, and not since that it stopped being;
/// - `believesFocus`: the app was not told since that the keyboard was taken from it;
/// - `isActive`: the app really is the frontmost one.
@MainActor
final class AppFocus {
  /// The 9 mouse event types intercepted by Codex's `SystemFocusStealPreventer.startSuppressingMenuDismissalEvents`.
  static let menuDismissalMouseTypes: [UInt64] = [1, 2, 6, 3, 4, 7, 25, 26, 27]

  let pid: pid_t
  private(set) var believesActive: Bool
  private(set) var believesFocus: Bool
  private(set) var isActive: Bool
  /// Where the events go. A test reads them here.
  private let send: (pid_t, CGEvent) -> Void
  private let watching: Bool
  private var tap: CFMachPort?
  private var tapSource: CFRunLoopSource?
  private var clickBox: Unmanaged<ClickBox>?
  /// What the app is really told.
  private var toldTap: ProcessTap?
  private var focusToken: UUID?
  /// Continuous background z-order observer (SkyLight event 808 + AXWindowCreated/AXSheetCreated/AXMenuOpened).
  private var orderingObserver: WindowOrderingObserver?
  /// Deadline while popup menu dismissal suppression is active for this app.
  private var menuSuppressionUntil: Date?
  private var menuSuppressionState: MenuDismissalState?
  private var menuDismissalTaps: [pid_t: ProcessTap] = [:]
  private var menuSuppressionTimer: Task<Void, Never>?

  /// - Parameter watching: Whether the taps are made that watch what the user and the window server do.
  ///   A test has no run loop to serve them.
  init(
    pid: pid_t, isActive: Bool? = nil, watching: Bool = true,
    send: @escaping (pid_t, CGEvent) -> Void = { pid, event in SynthesizedEvent.post(event, to: pid) }
  ) {
    self.pid = pid
    let active = isActive ?? (NSRunningApplication(processIdentifier: pid)?.isActive ?? false)
    // As Codex starts it: what is true of the app now is what it believes about being in front, and
    // whether it has the keyboard is what was last learnt of the window server.
    believesActive = active
    believesFocus = watching ? FocusStealPreventer.shared.isCurrentlyFocused(pid) : false
    self.isActive = active
    self.send = send
    self.watching = watching
    guard watching else { return }
    // What the app is really told: a notice FreeSky posted itself does not come through here.
    toldTap = ProcessTap(pid: pid, types: [13, 19, 20], place: .tailAppendEventTap, active: true) { [weak self] type, event in
      guard let self else { return true }
      return MainActor.assumeIsolated {
        self.told(type, event)
        return true
      }
    }
    focusToken = FocusStealPreventer.shared.startPreventingFocusStealing(
      for: pid,
      targetLostFocusHandler: { [weak self] in self?.lostFocus() },
      targetGainedFocusHandler: { [weak self] in self?.gainedFocus() }
    )
  }

  func stop() {
    stopMenuDismissalSuppression()
    stopWindowOrderingObserver()
    stopClickWatch()
    toldTap?.stop()
    toldTap = nil
    if let token = focusToken {
      focusToken = nil
      FocusStealPreventer.shared.stopPreventingFocusStealing(token: token)
    }
    if watching { AppFocuses.syncHeldBackgroundPids() }
  }

  deinit {
    menuSuppressionTimer?.cancel()
    for tap in menuDismissalTaps.values { tap.stop() }
    if let tapSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
      CFRunLoopSourceInvalidate(tapSource)
    }
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let clickBox {
      let box = clickBox.takeUnretainedValue()
      box.focus = nil
      box.port = nil
      clickBox.release()
    }
    toldTap?.stop()
    if let focusToken { FocusStealPreventer.shared.stopPreventingFocusStealing(token: focusToken) }
  }

  /// Whether a continuous `WindowOrderingObserver` is currently active for `pid`.
  var isObservingWindowOrder: Bool { orderingObserver?.isRunning == true }

  /// Starts the continuous `WindowOrderingObserver` for `pid` when watching a background app.
  func startWindowOrderingObserverIfNeeded() {
    guard watching, !isActive else { return }
    if let existing = orderingObserver {
      existing.start()
      return
    }
    let observer = WindowOrderingObserver(
      pid: pid,
      onMenuOpened: nil,
      onMenuClosed: { [weak self] in
        self?.stopMenuDismissalSuppression()
      }
    )
    observer.start()
    orderingObserver = observer
  }

  /// Stops the continuous `WindowOrderingObserver` if running.
  func stopWindowOrderingObserver() {
    orderingObserver?.stop()
    orderingObserver = nil
  }

  /// Whether popup menu dismissal suppression is currently active. Automatically expires once
  /// the deadline passes or when the app becomes genuinely frontmost.
  var isMenuDismissalSuppressed: Bool {
    guard !isActive, let until = menuSuppressionUntil else { return false }
    if Date() < until { return true }
    stopMenuDismissalSuppression()
    return false
  }

  /// Stops any active per-PID menu-dismissal mouse taps and clears the suppression timer/deadline.
  func stopMenuDismissalSuppression() {
    menuSuppressionUntil = nil
    menuSuppressionState = nil
    menuSuppressionTimer?.cancel()
    menuSuppressionTimer = nil
    for tap in menuDismissalTaps.values { tap.stop() }
    menuDismissalTaps.removeAll()
  }

  /// Suppresses spurious background deactivation, extra titlebar activation clicks, AND installs
  /// Codex-style active per-PID `CGEventTapCreateForPid` mouse taps on `pid` (and `menuPid` if
  /// distinct) for the 9 mouse event types, dropping mouse events aimed at other apps' windows so
  /// user clicks elsewhere never dismiss the background popup menu.
  func suppressMenuDismissal(for seconds: TimeInterval = 5.0, menuPid: pid_t? = nil) {
    guard seconds > 0, !isActive else {
      stopMenuDismissalSuppression()
      return
    }
    let deadline = Date().addingTimeInterval(seconds)
    if let existing = menuSuppressionUntil, existing > deadline {
      if let menuPid, menuPid != pid, watching {
        installMenuDismissalTap(for: menuPid, deadline: existing)
      }
      return
    }
    menuSuppressionUntil = deadline
    guard watching else { return }
    let allowed: Set<pid_t> = menuPid.map { [$0, pid] } ?? [pid]
    if let state = menuSuppressionState {
      state.extend(deadline: deadline, adding: menuPid)
    } else {
      menuSuppressionState = MenuDismissalState(deadline: deadline, allowedPids: allowed)
    }
    installMenuDismissalTap(for: pid, deadline: deadline)
    if let menuPid, menuPid != pid {
      installMenuDismissalTap(for: menuPid, deadline: deadline)
    }
    menuSuppressionTimer?.cancel()
    let waitNs = UInt64(max(0.05, seconds) * 1_000_000_000)
    menuSuppressionTimer = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: waitNs)
      guard !Task.isCancelled, let self else { return }
      if let until = self.menuSuppressionUntil, Date() >= until {
        self.stopMenuDismissalSuppression()
      }
    }
  }

  private func installMenuDismissalTap(for tapPid: pid_t, deadline: Date) {
    guard menuDismissalTaps[tapPid] == nil, let state = menuSuppressionState else { return }
    state.extend(deadline: deadline, adding: tapPid)
    let tap = ProcessTap(pid: tapPid, types: AppFocus.menuDismissalMouseTypes, place: .headInsertEventTap, active: true) { [weak self] _, event in
      guard !SynthesizedEvent.isOwnEvent(event) else { return true }
      let snap = state.snapshot()
      if Date() >= snap.deadline {
        Task { @MainActor [weak self] in self?.stopMenuDismissalSuppression() }
        return true
      }
      let wid = CGWindowID(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(51)))
      let ownerPid: pid_t?
      if wid != 0 {
        ownerPid = WindowServerSPI.windowOwner(for: wid)
      } else {
        let targetPid = Int32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(40)))
        ownerPid = targetPid > 0 ? targetPid : SessionGuard.windowOwner(at: event.location)
      }
      guard let ownerPid else { return true }
      return snap.allowedPids.contains(ownerPid)
    }
    if let tap { menuDismissalTaps[tapPid] = tap }
  }

  /// Makes the app believe it is in front and has the keyboard, as Codex's `enforceActiveState(for:)`.
  /// An app that believes it has the keyboard is told nothing. Any other that was not told it became
  /// active is told that, by a notice that names `window` and, when the window says where, by a click
  /// there. One that believes it is active already, and was told since that the keyboard was taken from
  /// it, is told that the keyboard is its again. What is believed then stays until the app is really in
  /// front and stops being, or `deactivate()` takes it. Says whether anything was sent.
  @discardableResult
  func enforce(window: SynthesizedEvent.Window?, point: CGPoint?) throws -> Bool {
    if believesFocus { return false }
    if watching, !isActive {
      startWindowOrderingObserverIfNeeded()
      WindowServerSPI.suppressAttention(for: pid)
    }
    if believesActive {
      send(pid, try SynthesizedEvent.keyFocusReturned())
    } else {
      send(pid, try SynthesizedEvent.appActivated(window: window))
      if let window, let point, !isMenuDismissalSuppressed {
        for event in SynthesizedEvent.click(at: point, button: .left, number: 1, count: 1, flags: [], window: window) { send(pid, event) }
      }
      believesActive = true
    }
    believesFocus = true
    watchClicks()
    return true
  }

  /// Takes the belief back, as Codex's `deactivateFocusEnforcer()`: only an app that is not really in
  /// front is told it stopped being active. One the user brought to the front meanwhile is left alone.
  /// When popup menu dismissal suppression is active, non-forced deactivations are skipped so an
  /// open menu stays open across transient follow-up actions.
  func deactivate(force: Bool = false) throws {
    if !force, isMenuDismissalSuppressed { return }
    stopMenuDismissalSuppression()
    stopWindowOrderingObserver()
    let liveActive = watching && (NSRunningApplication(processIdentifier: pid)?.isActive == true)
    if believesActive, !isActive, !liveActive { send(pid, try SynthesizedEvent.appDeactivated()) }
    believesActive = false
    believesFocus = false
    if liveActive { isActive = true }
    watchClicks()
  }

  /// The window server said, in a notice to this process, that the app stopped having the keyboard, or
  /// got it back: Codex's `targetLostFocusHandler` and `targetGainedFocusHandler`.
  func lostFocus() { believesFocus = false }
  func gainedFocus() { believesFocus = true }

  /// The frontmost app changed. One that was in front and is not any more was told so by the system,
  /// so nothing is left of what FreeSky told it.
  func frontmostChanged(active: Bool) {
    if active || isActive {
      stopMenuDismissalSuppression()
    }
    if active {
      stopWindowOrderingObserver()
    }
    if isActive, !active {
      believesActive = false
      believesFocus = false
    }
    isActive = active
    watchClicks()
  }

  /// What the app was really told, as Codex's enforcer learns it from a tap on what the app is given.
  func told(_ type: CGEventType, _ event: CGEvent) {
    guard
      let beliefs = KeyFocus.beliefs(after: type.rawValue, subtype: event.getIntegerValueField(SynthesizedEvent.field(83)))
    else { return }
    believesActive = beliefs.active
    believesFocus = beliefs.focus
    watchClicks()
  }

  /// While the app believes it is in front and is not, a click of the user's on its window would not
  /// bring it to the front: an app that believes it is active does not activate itself on a click. So
  /// clicks are watched for, as Codex does, and the app is really activated then.
  private func watchClicks() {
    guard watching else { return }
    if believesActive, !isActive {
      startWindowOrderingObserverIfNeeded()
      AppFocuses.syncHeldBackgroundPids()
      guard tap == nil else { return }
      let mask: CGEventMask = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(0) { $0 | 1 << $1.rawValue }
      let retained = Unmanaged.passRetained(ClickBox(focus: self))
      guard let created = CGEvent.tapCreate(
        tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
        callback: clickWatch, userInfo: retained.toOpaque()
      ) else {
        retained.release()
        return
      }
      guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0) else {
        CGEvent.tapEnable(tap: created, enable: false)
        CFMachPortInvalidate(created)
        retained.release()
        return
      }
      retained.takeUnretainedValue().port = created
      CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
      tap = created
      tapSource = source
      clickBox = retained
    } else {
      stopClickWatch()
      stopWindowOrderingObserver()
      AppFocuses.syncHeldBackgroundPids()
    }
  }

  private func stopClickWatch() {
    if let tapSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
      CFRunLoopSourceInvalidate(tapSource)
      self.tapSource = nil
    }
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
      self.tap = nil
    }
    if let clickBox {
      let box = clickBox.takeUnretainedValue()
      box.focus = nil
      box.port = nil
      clickBox.release()
      self.clickBox = nil
    }
  }

  /// A mouse event of the user's on its way to some app. One that actually lands on a visible window of
  /// `pid` (not covered by another app's window, and not posted by any FreeSky process) deactivates
  /// synthetic focus first and brings `pid` to the front for real. The event itself is never changed.
  fileprivate func clicked(_ event: CGEvent) {
    guard !SynthesizedEvent.isOwnEvent(event) else { return }
    let targetPid = event.getIntegerValueField(SynthesizedEvent.field(40))
    let hitsTarget: Bool
    if targetPid > 0 {
      hitsTarget = targetPid == Int64(pid)
    } else {
      guard let hitWindow = Apps.windowAt(point: event.location) else { return }
      hitsTarget = Apps.shownWindows(pid: pid).contains { $0.id == hitWindow }
    }
    guard hitsTarget, let app = NSRunningApplication(processIdentifier: pid) else { return }
    try? deactivate(force: true)
    _ = AppFocuses.activate(app)
  }
}

/// Retained weak-box for the click-watch event tap so callbacks never touch a deallocated `AppFocus`.
private final class ClickBox {
  weak var focus: AppFocus?
  var port: CFMachPort?
  init(focus: AppFocus) { self.focus = focus }
}

/// The callback of the click watch. It runs on the main run loop's thread, where `AppFocus` lives.
private let clickWatch: CGEventTapCallBack = { _, type, event, info in
  if let info {
    let box = Unmanaged<ClickBox>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let port = box.port { CGEvent.tapEnable(tap: port, enable: true) }
      return Unmanaged.passUnretained(event)
    }
    let copied = event.copy() ?? event
    Task { @MainActor in box.focus?.clicked(copied) }
  }
  return Unmanaged.passUnretained(event)
}

// MARK: - Settling

/// Why a click that needed the app to believe it was in front was not sent: what was started did not
/// settle. They are the errors Codex's `safelyEnforceActiveState(for:)` stops with.
enum SettleFailure: Error {
  /// The app in front was told of activations or gestures until the time was up.
  case notQuiet
  /// Another app came to the front meanwhile.
  case frontChanged(pid: pid_t?)
  /// The app came to the front for real, and the app with this pid that was in front could not be put back.
  case notRestored(pid: pid_t)
  /// A window of the app that is in front could not be put back.
  case unreadable(AXError)
}

/// What decides the settling, apart from the clock and the system, so that each rule can be followed.
enum Settle {
  /// The times Codex keeps, in seconds.
  enum Timing {
    /// How long an app that is in front is given to say so.
    static let admits = 0.25
    /// How long the app is given to take the notice it was sent.
    static let takes = 1.0
    /// How long the app in front must have been left alone before the click follows.
    static let quiet = 0.1
    /// How long it may all take.
    static let limit = 2.0
    /// How long between two looks.
    static let step = 0.01
  }

  /// Event types as an app receives them (the values of `NSEventType`): the notices AppKit defines, and
  /// a gesture beginning and ending. They say that an activation or a gesture is going on.
  static let activationTypes: [UInt64] = [13, 19, 20]
  /// What macOS routes to the app that has the keyboard: a key going down or up, and the flags changing.
  static let routedTypes: [UInt64] = [10, 11, 12]
  /// The field that carries the subtype of an AppKit-defined notice.
  static let subtype = CGEventField(rawValue: 83) ?? .mouseEventNumber
  /// The subtypes with which AppKit notes to itself that a window stopped looking key or main: an
  /// effect of the activation started here, not something going on besides it.
  private static let ownSubtypes: Set<Int16> = [22, 23]

  static func mask(_ types: [UInt64]) -> CGEventMask { types.reduce(0) { $0 | 1 << $1 } }

  /// Whether an event given to the app in front says that an activation or a gesture is going on.
  /// `type` is the event's type as the app receives it.
  static func inFlux(_ type: UInt32, subtype: Int16?) -> Bool {
    switch type {
    case 19, 20: return true
    case 13:
      // A notice without a subtype read is counted: what it was is then unknown.
      guard let subtype else { return true }
      return !ownSubtypes.contains(subtype)
    default: return false
    }
  }

  /// Whether the window with number `user`, among `windows` from the front back, has a window of the
  /// app with `pid` drawn over it. Only windows at the same level count: one that floats above
  /// everything is there on purpose.
  static func covered(_ windows: [(number: CGWindowID, pid: pid_t, layer: Int)], user: CGWindowID, by pid: pid_t) -> Bool {
    guard let at = windows.firstIndex(where: { $0.number == user }) else { return false }
    let layer = windows[at].layer
    return windows[..<at].contains { $0.pid == pid && $0.layer == layer }
  }

  /// Whether macOS lets this process watch what an app is given: a tap can be made on what this process
  /// itself is given, and is taken away again.
  static func canWatch() -> Bool {
    guard let tap = ProcessTap(pid: getpid(), types: [13], { _, _ in true }) else { return false }
    tap.stop()
    return true
  }

  /// The windows on screen now, from the front back, with who owns each and at what level it is.
  static func onScreen() -> [(number: CGWindowID, pid: pid_t, layer: Int)] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { entry in
      guard let number = entry[kCGWindowNumber as String] as? CGWindowID, let pid = entry[kCGWindowOwnerPID as String] as? pid_t else { return nil }
      return (number, pid, entry[kCGWindowLayer as String] as? Int ?? 0)
    }
  }
}

/// A tap on what is delivered to one process, served by the main run loop: Codex's `EventTap`, over
/// `CGEventTapCreateForPid`. It sees nothing when the process is not trusted for Accessibility, and is
/// then not made.
private final class ProcessTap {
  private final class Listener {
    let filter: (CGEventType, CGEvent) -> Bool
    /// The tap this listener belongs to, for when macOS stops it and it is started again.
    var port: CFMachPort?
    init(_ filter: @escaping (CGEventType, CGEvent) -> Bool) { self.filter = filter }
  }

  private let lock = NSLock()
  private var listener: Unmanaged<Listener>?
  private var port: CFMachPort?
  private var source: CFRunLoopSource?

  /// - Parameter active: Whether the tap may hold an event back by `filter` returning false. One that
  ///   only listens is told of every event, and cannot stop any.
  init?(pid: pid_t, types: [UInt64], place: CGEventTapPlacement = .headInsertEventTap, active: Bool = false, _ filter: @escaping (CGEventType, CGEvent) -> Bool) {
    let listener = Unmanaged.passRetained(Listener(filter))
    guard let port = CGEvent.tapCreateForPid(
      pid: pid, place: place, options: active ? .defaultTap : .listenOnly, eventsOfInterest: Settle.mask(types), callback: ProcessTap.delivered,
      userInfo: listener.toOpaque()
    ) else {
      listener.release()
      return nil
    }
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
      listener.release()
      return nil
    }
    self.listener = listener
    self.port = port
    self.source = source
    listener.takeUnretainedValue().port = port
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
  }

  deinit {
    stop()
  }

  func stop() {
    lock.lock()
    let listener = self.listener
    let port = self.port
    let source = self.source
    self.listener = nil
    self.port = nil
    self.source = nil
    lock.unlock()
    if let source {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      CFRunLoopSourceInvalidate(source)
    }
    if let port {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
    }
    if let listener {
      listener.takeUnretainedValue().port = nil
      listener.release()
    }
  }

  private static let delivered: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    let listener = Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      // macOS stopped the tap for answering late, or for the user's input: it is started again, and this event is not touched.
      if let port = listener.port { CGEvent.tapEnable(tap: port, enable: true) }
      return Unmanaged.passUnretained(event)
    }
    return listener.filter(type, event) ? Unmanaged.passUnretained(event) : nil
  }
}

/// A watching that has started, ended by `stop`.
final class Watching {
  let stop: () -> Void
  init(_ stop: @escaping () -> Void) { self.stop = stop }
}

/// When the app in front was last given a notice that an activation or a gesture is going on. Nil when
/// it was not, or the last one was forgotten.
private final class Activity {
  private let lock = NSLock()
  private var last: Double?

  func saw() {
    lock.lock()
    last = ProcessInfo.processInfo.systemUptime
    lock.unlock()
  }

  func read() -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return last
  }

  func forget() {
    lock.lock()
    last = nil
    lock.unlock()
  }
}

extension AppFocus {
  /// Everything the settling looks at and does besides waiting. The one that runs is made by
  /// `surroundings()`; a test writes its own to follow each rule.
  struct Surroundings {
    var now: () -> Double
    var frontmost: () -> pid_t?
    /// Whether the app says it is in front; nil when it does not say.
    var believes: () throws -> Bool?
    var pause: () async throws -> Void
    /// Starts watching the app in front and this app; the watching is ended through what it returns.
    var watch: () -> Watching
    /// When the app in front was last told of an activation or a gesture.
    var activity: () -> Double?
    var forgetActivity: () -> Void
    /// The window of the app in front that has the keyboard, and how a window of this app drawn over
    /// it is found and undone.
    var userWindow: (pid_t) -> (covered: () -> Bool, raise: () throws -> Void)?
    /// Puts an app back in front. Says whether it could be.
    var putFrontBack: (pid_t) -> Bool
  }

  /// Lets what the enforcement started settle, as Codex's `safelyEnforceActiveState(for:)` does before
  /// an action that needs the belief is sent. The app is given a second to say it is in front. The
  /// window that has the keyboard in the app that is really in front is noted, and put back in front
  /// should a window of this app come over it (repeatedly if the target app pops a window more than
  /// once). Meanwhile two taps listen: the app in front for notices that an activation or a gesture
  /// is going on, this app for keys and flag changes that macOS routed to it, which are then also
  /// given to the app in front. The action follows once the app in front has been left alone for a
  /// tenth of a second. Another app coming to the front meanwhile, or two seconds passing, ends it;
  /// this app coming to the front for real has the front given back to the app that had it (rate-limited
  /// via `NSRunningApplication.activate(options: [])` + `AXRaise`, never spamming LaunchServices).
  /// Says whether the user's window was put back.
  @discardableResult
  func settle(_ given: Surroundings? = nil) async throws -> Bool {
    let s = given ?? surroundings()
    let since = s.now()
    let front = s.frontmost()
    if front == nil || front == pid {
      // An app that is in front already is given a moment to say so.
      let until = since + Settle.Timing.admits
      while try s.believes() != true, s.now() < until { try await s.pause() }
    }
    let user = front.flatMap { $0 == pid ? nil : s.userWindow($0) }
    let watching = front == pid ? nil : s.watch()
    defer { watching?.stop() }
    var raised = false
    var lastRaisedAt: Double?
    var lastPutBackAt: Double?
    while true {
      let now = s.now()
      guard now - since < Settle.Timing.limit else { throw SettleFailure.notQuiet }
      let current = s.frontmost()
      if let current, let front, current == pid, front != pid {
        // The target app came to the front during synthetic activation. Restore the front app
        // cleanly without spamming activation on every 10ms poll tick.
        s.forgetActivity()
        if lastPutBackAt == nil || now - lastPutBackAt! >= 0.15 {
          guard s.putFrontBack(front) else { throw SettleFailure.notRestored(pid: front) }
          lastPutBackAt = now
        }
        try await s.pause()
        continue
      }
      lastPutBackAt = nil
      if let front {
        guard let current, current == front else { throw SettleFailure.frontChanged(pid: current) }
      } else if let current, current != pid {
        throw SettleFailure.frontChanged(pid: current)
      }
      if let user {
        if user.covered() {
          if lastRaisedAt == nil || now - lastRaisedAt! >= 0.08 {
            try user.raise()
            raised = true
            lastRaisedAt = now
          }
        } else {
          lastRaisedAt = nil
        }
      }
      if try s.believes() == false, now - since < Settle.Timing.takes {
        // Told, and not yet taken: the app has the rest of the second.
        try await s.pause()
        continue
      }
      if let last = s.activity(), now - last < Settle.Timing.quiet {
        try await s.pause()
        continue
      }
      return raised
    }
  }

  /// The settling on this Mac.
  private func surroundings() -> Surroundings {
    let pid = self.pid
    let activity = Activity()
    return Surroundings(
      now: { ProcessInfo.processInfo.systemUptime },
      frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
      believes: { try Ax.believesFrontmost(pid).map { $0 == true } },
      pause: {
        try Task.checkCancellation()
        try await Task.sleep(nanoseconds: UInt64(Settle.Timing.step * 1_000_000_000))
      },
      watch: {
        guard let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier, owner != pid else {
          return Watching {}
        }
        // The notices the app in front is given: each says that something is going on.
        let notices = ProcessTap(pid: owner, types: Settle.activationTypes) { type, event in
          let subtype = type.rawValue == 13 ? Int16(truncatingIfNeeded: event.getIntegerValueField(Settle.subtype)) : nil
          if Settle.inFlux(type.rawValue, subtype: subtype) { activity.saw() }
          return true
        }
        // Keys meant for this app while settling: redirect them to the app that really has the
        // front without letting them also reach `pid`, unless FocusStealPreventer is already
        // redirecting keys for `pid` (so they are never duplicated).
        let routed = ProcessTap(pid: pid, types: Settle.routedTypes, active: true) { _, event in
          guard
            !SynthesizedEvent.isOwnEvent(event),
            event.getIntegerValueField(SynthesizedEvent.field(40)) == Int64(pid),
            !FocusStealPreventer.shared.isRedirecting(target: pid)
          else { return true }
          event.postToPid(owner)
          return false
        }
        return Watching { notices?.stop(); routed?.stop() }
      },
      activity: { activity.read() },
      forgetActivity: { activity.forget() },
      userWindow: { owner in
        guard let element = WindowServerSPI.frontmostWindowElement(of: owner), let number = Ax.windowNumber(of: element) else { return nil }
        return (
          covered: { Settle.covered(Settle.onScreen(), user: number, by: pid) },
          raise: {
            let status = AXUIElementPerformAction(element, "AXRaise" as CFString)
            guard status == .success else { throw SettleFailure.unreadable(status) }
          }
        )
      },
      putFrontBack: { owner in
        guard let frontApp = NSRunningApplication(processIdentifier: owner) else { return false }
        let ok = frontApp.activate(options: [])
        if let element = WindowServerSPI.frontmostWindowElement(of: owner) {
          _ = AXUIElementPerformAction(element, "AXRaise" as CFString)
        }
        WindowServerSPI.suppressAttention(for: pid)
        return ok
      }
    )
  }
}

// MARK: - The keyboard kept from being taken

/// What decides whether what the window server tells an app about the keyboard reaches it, written so
/// that each rule can be followed without a window server. The state is that of Codex's
/// `SystemFocusStealPreventer`.
enum KeyFocus {
  /// A notice the window server sends a process about another one. As AppKit takes them: a notice that
  /// the keyboard was taken makes the process give the keyboard up, so that one is sent to the process
  /// that loses it and names the one that took it; one that the keyboard came back makes the process
  /// take it.
  struct Notice: Equatable {
    enum Kind: Equatable { case taken, returned, other }
    /// The process the notice is sent to.
    var to: pid_t
    /// The process it is about.
    var about: pid_t
    var kind: Kind
  }

  /// What is held back.
  struct Held: Equatable {
    /// The process that has the keyboard, as the notices to this process last said.
    var focus: pid_t?
    /// An app FreeSky works in that took the keyboard from another app, and that app. Nil when nothing
    /// is held back.
    var thief: pid_t?
    var victim: pid_t?
  /// A notice that the keyboard came back was held back for the victim already.
  var returnedHeld = false
  /// A later notice said the thief is the one that has the keyboard (Codex's mode 1). It is said once.
  var thiefNamed = false
  }

  /// An app to be told that it got, or lost, the keyboard.
  struct Change: Equatable { var pid: pid_t; var gained: Bool }

  /// The fields of a process notification: which process it is for and which it is about, and its kind
  /// by the subtype it carries. Nil for anything that is not a notice about the keyboard.
  static func read(_ event: CGEvent) -> Notice? {
    func pid(_ field: UInt32) -> pid_t { Int32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(field))) }
    let kind: Notice.Kind
    switch UInt16(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(64))) {
    case 0x4000: kind = .taken
    case 0x8000: kind = .returned
    default: kind = .other
    }
    let about = pid(73)
    if kind == .other && about <= 0 { return nil }
    return Notice(to: pid(40), about: about, kind: kind)
  }

  /// What an app believes afterwards about being in front and having the keyboard, when the window
  /// server gave it an event of `type`: a gesture beginning in it, or a notice that it stopped being
  /// active, ends both; a gesture ending in it says both. Nil when the event says nothing about it.
  static func beliefs(after type: UInt32, subtype: Int64?) -> (active: Bool, focus: Bool)? {
    switch type {
    case 19: return (false, false)
    case 20: return (true, true)
    case 13: return subtype == 2 ? (false, false) : nil
    default: return nil
    }
  }

  private typealias GetKeyFocusFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt64>) -> Int32
  private typealias GetProcessPIDFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> Int32
  private typealias ReleaseKeyFocusFn = @convention(c) (UInt32) -> Int32

  private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
  private static let skyLightHandle: UnsafeMutableRawPointer? = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
  private static let hiServicesHandle: UnsafeMutableRawPointer? = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY)

  private static func lookup(_ name: String, in handle: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    dlsym(rtldDefault, name) ?? handle.flatMap { dlsym($0, name) }
  }

  private static let getKeyFocusSymbol: GetKeyFocusFn? = lookup("CPSGetKeyFocusProcess", in: skyLightHandle).map { unsafeBitCast($0, to: GetKeyFocusFn.self) }
  private static let getProcessPIDSymbol: GetProcessPIDFn? = lookup("GetProcessPID", in: hiServicesHandle).map { unsafeBitCast($0, to: GetProcessPIDFn.self) }
  private static let releaseKeyFocusSymbol: ReleaseKeyFocusFn? = lookup("CPSReleaseKeyFocusWithID", in: skyLightHandle).map { unsafeBitCast($0, to: ReleaseKeyFocusFn.self) }

  /// The process that has the keyboard, as the window server keeps it: Codex's
  /// `getKeyFocusProcess(&psn, &flag)`. Nil when it does not say: it answers 1003 to a process that has
  /// no application object and so no connection to the window server.
  static func focusProcess() -> pid_t? {
    // Two pointers: the process, and a widened out-flag (`UInt64`) so whether the window server fills
    // 1 byte or 4 bytes, it never overflows the stack.
    guard let getKeyFocus = getKeyFocusSymbol, let getProcessPID = getProcessPIDSymbol else { return nil }
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
    var flag: UInt64 = 0
    let status = getKeyFocus(&psn, &flag)
    guard status == 0 else { return nil }
    var pid: pid_t = 0
    return getProcessPID(&psn, &pid) == 0 ? pid : nil
  }

  /// Whether the app that lost the keyboard is told so. It is not when the app that took it is one
  /// FreeSky works in, unless that app is the one that had the keyboard already, or is a background
  /// process, one macOS keeps from coming to the front: input methods, panels and agents take the
  /// keyboard that way, and that is not held back. (Codex's 40091, read to its returns on 2026-12-05.)
  static func tellsTaken(about thief: pid_t, focus: pid_t?, protected: [pid_t], background: Bool) -> Bool {
    !(protected.contains(thief) && thief != focus && !background)
  }

  /// Whether an app whose keyboard came back is told so: not when a notice was held back for the app
  /// that lost it, and none has been held back since.
  static func tellsReturned(to pid: pid_t, held: Held) -> Bool {
    held.thief == nil || held.returnedHeld || held.victim != pid
  }

  /// The process a key on its way to `target` is given to instead: the app the keyboard was taken from,
  /// for a key of anyone else's meant for the app that took it. Nil when the key is left as it is.
  static func redirected(target: pid_t, source: pid_t, own: pid_t, held: Held) -> pid_t? {
    guard let thief = held.thief, let victim = held.victim, thief == target, source != own else { return nil }
    return victim
  }

  /// Nothing held back any more.
  static func release(_ held: inout Held) {
    held.thief = nil
    held.victim = nil
    held.returnedHeld = false
    held.thiefNamed = false
  }

  /// What follows a notice that the keyboard was taken or came back: whether it passes, and what is
  /// held back afterwards. As in Codex, which app is in front plays no part: of the three takeovers
  /// measured on 2026-12-05, each lost the keyboard from the app in front.
  /// - Parameter background: The app that took the keyboard is one macOS keeps from coming to the front.
  @discardableResult
  static func passing(_ notice: Notice, held: inout Held, protected: [pid_t], background: Bool) -> Bool {
    switch notice.kind {
    case .taken:
      guard !tellsTaken(about: notice.about, focus: held.focus, protected: protected, background: background) else {
        release(&held)
        return true
      }
      held.thief = notice.about
      held.victim = notice.to
      held.returnedHeld = false
      held.thiefNamed = false
      return false
    case .returned:
      guard !tellsReturned(to: notice.to, held: held) else { return true }
      held.returnedHeld = true
      return false
    case .other:
      // Always passes; what is learnt from it is `learning`'s.
      return true
    }
  }

  /// What follows a notice that says which process has the keyboard now (`pid`): the apps FreeSky works
  /// in that are to be told they got it, or lost it, and what becomes of a takeover that is held back.
  /// An app is not told it got, or lost, the keyboard by the very takeover that is held back for it.
  /// A held takeover ends when the notice names neither the app that took the keyboard nor the one it
  /// was taken from, as when the user goes to another app; the first time it names the app that took it,
  /// the keyboard is to be handed back (Codex's 40095, read to its returns on 2026-12-05). Says whether.
  @discardableResult
  static func learning(_ pid: pid_t, held: inout Held, protected: [pid_t], changes: inout [Change]) -> Bool {
    guard pid > 0 else { return false }
    let before = held.focus
    held.focus = pid
    for app in protected where held.thief != app || held.returnedHeld {
      if app == pid, app != before { changes.append(Change(pid: app, gained: true)) }
      if app == before, app != pid { changes.append(Change(pid: app, gained: false)) }
    }
    guard let thief = held.thief else { return false }
    if thief == pid {
      // Said once: the app that took the keyboard is the one that has it, as the window server now says.
      guard !held.thiefNamed else { return false }
      held.thiefNamed = true
      return true
    }
    // The app it was taken from being named changes nothing; any other process ends what was held back.
    if held.victim != pid { release(&held) }
    return false
  }

  /// Hands a takeover back, as Codex's `releaseKeyFocus(withID:)`: the window server is asked to end the
  /// key focus its notice names in field 71. Read in SkyLight on 2026-12-05: with an id the server ends
  /// the takeover that has it, whoever took it; with 0 it ends a takeover of the process that asks, and
  /// answers an error when it has none. The notices measured carried 0 there, and FreeSky never takes the
  /// keyboard, so nothing is expected of it; what the window server answers is not kept, as Codex keeps
  /// a log line at most.
  static func handBack(_ event: CGEvent) {
    handBack(id: UInt32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(71))))
  }

  static func handBack(id: UInt32) {
    guard let releaseKeyFocus = releaseKeyFocusSymbol else { return }
    _ = releaseKeyFocus(id)
  }
}

/// Codex's `SystemFocusStealPreventer`: keeps an app FreeSky works in from taking the keyboard away
/// from the app the user is in, while FreeSky tells that app it is in front. Two taps do it, both able
/// to hold an event back, both able to make nothing when this process is not trusted for Accessibility:
///
/// - one on the notices the window server sends about the keyboard. The app that lost the keyboard is
///   not told so when an app FreeSky works in took it, nor told once that it came back; the notices say
///   which process has the keyboard, which is what tells an app it works in that its keyboard went
///   away or came back, and they end what is held back;
/// - one for each app FreeSky works in, on the keys on their way to it. A key of anyone else's meant
///   for the app that took the keyboard is given to the app it was taken from instead.
///
/// Not taken from Codex: holding back the events that would close a menu FreeSky is working in.
final class FocusStealPreventer {
  static let shared = FocusStealPreventer()

  private final class Record {
    let token = UUID()
    let pid: pid_t
    let lost: () -> Void
    let gained: () -> Void
    let keys: ProcessTap?

    init(pid: pid_t, lost: @escaping () -> Void, gained: @escaping () -> Void, keys: ProcessTap?) {
      self.pid = pid
      self.lost = lost
      self.gained = gained
      self.keys = keys
    }
  }

  private let lock = NSLock()
  private var records: [Record] = []
  private var held: KeyFocus.Held
  private var noticeTap: NoticeTap?

  private init() {
    held = KeyFocus.Held(focus: KeyFocus.focusProcess() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier)
  }

  /// Whether any event taps are currently installed.
  var hasActiveTaps: Bool {
    lock.lock()
    defer { lock.unlock() }
    return noticeTap != nil || !records.isEmpty
  }

  /// Whether the window server last said the app with `pid` has the keyboard.
  func isCurrentlyFocused(_ pid: pid_t) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return held.focus == pid
  }

  /// Whether `FocusStealPreventer` is actively redirecting keystrokes away from `target`.
  func isRedirecting(target: pid_t) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return held.thief == target && held.victim != nil
  }

  /// Keeps the keyboard from being taken from another app by the app with `pid`. Its handlers are told,
  /// as Codex's `targetLostFocusHandler` and `targetGainedFocusHandler`, when a notice says the app
  /// lost the keyboard, or got it. Returns a unique registration token.
  @discardableResult
  func startPreventingFocusStealing(for pid: pid_t, targetLostFocusHandler: @escaping () -> Void, targetGainedFocusHandler: @escaping () -> Void) -> UUID {
    let keys = ProcessTap(pid: pid, types: Settle.routedTypes, place: .tailAppendEventTap, active: true) { [weak self] type, event in
      self?.keys(type, event) ?? true
    }
    let record = Record(pid: pid, lost: targetLostFocusHandler, gained: targetGainedFocusHandler, keys: keys)
    var createdNotice: NoticeTap?
    lock.lock()
    let needsNotice = noticeTap == nil
    lock.unlock()
    if needsNotice {
      let candidate = NoticeTap { [weak self] type, event in self?.notice(type, event) ?? true }
      if candidate.made { createdNotice = candidate }
    }
    var discardNotice: NoticeTap?
    lock.lock()
    if let createdNotice {
      if noticeTap == nil {
        noticeTap = createdNotice
      } else {
        discardNotice = createdNotice
      }
    }
    records.append(record)
    lock.unlock()
    discardNotice?.stop()
    return record.token
  }

  func stopPreventingFocusStealing(token: UUID) {
    var removedKeys: [ProcessTap] = []
    var stoppedNotice: NoticeTap?
    lock.lock()
    for record in records where record.token == token {
      if let keys = record.keys { removedKeys.append(keys) }
    }
    records.removeAll { $0.token == token }
    if let thief = held.thief, !records.contains(where: { $0.pid == thief }) {
      KeyFocus.release(&held)
    }
    if records.isEmpty {
      stoppedNotice = noticeTap
      noticeTap = nil
    }
    lock.unlock()
    for tap in removedKeys { tap.stop() }
    stoppedNotice?.stop()
  }

  func stopPreventingFocusStealing(for pid: pid_t) {
    var removedKeys: [ProcessTap] = []
    var stoppedNotice: NoticeTap?
    lock.lock()
    for record in records where record.pid == pid {
      if let keys = record.keys { removedKeys.append(keys) }
    }
    records.removeAll { $0.pid == pid }
    if held.thief == pid { KeyFocus.release(&held) }
    if records.isEmpty {
      stoppedNotice = noticeTap
      noticeTap = nil
    }
    lock.unlock()
    for tap in removedKeys { tap.stop() }
    stoppedNotice?.stop()
  }

  /// Stops every installed tap and clears held focus-steal state before process exit.
  func stopAll() {
    lock.lock()
    let removedKeys = records.compactMap(\.keys)
    let stoppedNotice = noticeTap
    records.removeAll()
    noticeTap = nil
    KeyFocus.release(&held)
    lock.unlock()
    for tap in removedKeys { tap.stop() }
    stoppedNotice?.stop()
  }

  /// The user genuinely activated `pid`: if `pid` was previously held back as a thief, release the
  /// hold so the user's typing goes to the app they chose.
  func applicationActivated(_ pid: pid_t) {
    lock.lock()
    if held.thief == pid {
      KeyFocus.release(&held)
      held.focus = pid
    }
    lock.unlock()
  }

  /// `pid` terminated: clear any held state referencing it so keystrokes are never posted to a dead PID.
  func applicationTerminated(_ pid: pid_t) {
    lock.lock()
    if held.thief == pid || held.victim == pid { KeyFocus.release(&held) }
    if held.focus == pid { held.focus = nil }
    lock.unlock()
  }

  /// Whether macOS lets this process hold back what apps are told about the keyboard: tried by making
  /// the tap on the notices and taking it away again.
  static func canHoldBack() -> Bool {
    let tap = NoticeTap { _, _ in true }
    tap.stop()
    return tap.made
  }

  /// A notice on its way to a process. Says whether it goes on.
  private func notice(_ type: CGEventType, _ event: CGEvent) -> Bool {
    guard type.rawValue == 21, let notice = KeyFocus.read(event) else { return true }
    // Codex learns which process has the keyboard from the notices addressed to its own process.
    // Measured on 2026-12-05 with a tap FreeSky's kind can make: the notices that say which app is in
    // front go to some thirty system agents and to none of FreeSky's kind, and every notice of another
    // kind named, in field 73, the process that has the keyboard. So FreeSky learns from them all.
    let background = notice.kind == .taken && NSRunningApplication(processIdentifier: notice.about)?.activationPolicy == .prohibited
    let releaseID = UInt32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(71)))
    var handlers: [() -> Void] = []
    let handsBack: Bool
    let passes: Bool
    lock.lock()
    let protected = records.map(\.pid)
    var changes: [KeyFocus.Change] = []
    handsBack = notice.kind == .other && KeyFocus.learning(notice.about, held: &held, protected: protected, changes: &changes)
    passes = notice.kind == .other
      || KeyFocus.passing(notice, held: &held, protected: protected, background: background)
    for change in changes {
      for record in records where record.pid == change.pid { handlers.append(change.gained ? record.gained : record.lost) }
    }
    lock.unlock()
    for handler in handlers { Task { @MainActor in handler() } }
    if handsBack {
      DispatchQueue.global(qos: .userInitiated).async { KeyFocus.handBack(id: releaseID) }
    }
    return passes
  }

  /// A key on its way to an app FreeSky works in. Says whether it goes on.
  private func keys(_ type: CGEventType, _ event: CGEvent) -> Bool {
    guard !SynthesizedEvent.isOwnEvent(event) else { return true }
    guard let target = KeyFocus.redirected(
      target: Int32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(40))),
      source: Int32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(41))),
      own: getpid(), held: heldNow()
    ) else { return true }
    event.postToPid(target)
    return false
  }

  private func heldNow() -> KeyFocus.Held {
    lock.lock()
    defer { lock.unlock() }
    return held
  }
}

/// A tap on what the window server sends every process, served by the main run loop: Codex's `EventTap`
/// over `CGEventTapCreate`, where it puts it. It is not made when this process is not trusted for
/// Accessibility.
private final class NoticeTap {
  private final class Listener {
    let filter: (CGEventType, CGEvent) -> Bool
    var port: CFMachPort?
    init(_ filter: @escaping (CGEventType, CGEvent) -> Bool) { self.filter = filter }
  }

  /// Whether the tap was made.
  let made: Bool
  private let lock = NSLock()
  private var listener: Unmanaged<Listener>?
  private var port: CFMachPort?
  private var source: CFRunLoopSource?

  init(_ filter: @escaping (CGEventType, CGEvent) -> Bool) {
    // The notices about processes (21), as Codex's tap: where the session's events are annotated, behind every other tap.
    let listener = Unmanaged.passRetained(Listener(filter))
    guard let port = CGEvent.tapCreate(
      tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap, eventsOfInterest: CGEventMask(1) << 21,
      callback: NoticeTap.delivered, userInfo: listener.toOpaque()
    ) else {
      listener.release()
      made = false
      self.listener = nil
      return
    }
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
      listener.release()
      made = false
      self.listener = nil
      return
    }
    made = true
    self.listener = listener
    self.port = port
    self.source = source
    listener.takeUnretainedValue().port = port
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
  }

  deinit {
    stop()
  }

  func stop() {
    lock.lock()
    let listener = self.listener
    let port = self.port
    let source = self.source
    self.listener = nil
    self.port = nil
    self.source = nil
    lock.unlock()
    if let source {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      CFRunLoopSourceInvalidate(source)
    }
    if let port {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
    }
    if let listener {
      listener.takeUnretainedValue().port = nil
      listener.release()
    }
  }

  private static let delivered: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    let listener = Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let port = listener.port { CGEvent.tapEnable(tap: port, enable: true) }
      return Unmanaged.passUnretained(event)
    }
    return listener.filter(type, event) ? Unmanaged.passUnretained(event) : nil
  }
}

/// The apps this process has told something about being in front.
@MainActor
enum AppFocuses {
  private static var items: [pid_t: AppFocus] = [:]
  private static var watching = false

  /// The existing enforcer of `pid`, or nil when none has been created yet.
  static func existing(_ pid: pid_t) -> AppFocus? {
    items[pid]
  }

  /// The enforcer of the app with `pid`, made the first time it is asked for.
  static func of(_ pid: pid_t) -> AppFocus {
    if let focus = items[pid] { return focus }
    let focus = AppFocus(pid: pid)
    items[pid] = focus
    watchFrontmost()
    return focus
  }

  /// Brings `app` to the front using LaunchServices so cooperative activation on macOS 14+ works
  /// even when FreeSky itself is not the active application.
  @discardableResult
  static func activate(_ app: NSRunningApplication) -> Bool {
    if app.isActive { return true }
    if let url = app.bundleURL {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = true
      NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
      return true
    }
    return app.activate(options: [.activateAllWindows]) || app.activate(options: [])
  }

  /// Async variant of `activate(_:)` that awaits LaunchServices completion.
  @discardableResult
  static func activateAsync(_ app: NSRunningApplication) async -> Bool {
    if app.isActive { return true }
    if let url = app.bundleURL {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = true
      if (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil { return true }
    }
    return app.activate(options: [.activateAllWindows]) || app.activate(options: [])
  }

  /// Tells every app that still believes it is in front, and is not, that it stopped, and stops all
  /// installed event taps and window-ordering observers.
  static func releaseAll() {
    let existing = Array(items.values)
    items.removeAll()
    for focus in existing {
      try? focus.deactivate(force: true)
      focus.stop()
    }
    FocusStealPreventer.shared.stopAll()
    SessionGuard.shared.updateHeldBackgroundPids([])
  }

  /// Syncs currently held background-activated PIDs into `SessionGuard` so continuous user
  /// intervention monitoring stays active while any background app is held, and tears down
  /// automatically once none remain.
  static func syncHeldBackgroundPids() {
    let held = Set(items.values.compactMap { ($0.believesActive && !$0.isActive) ? $0.pid : nil })
    SessionGuard.shared.updateHeldBackgroundPids(held)
  }

  /// Clean shutdown before `exit()`: deactivates any held apps, tears down all event taps so
  /// WindowServer never stalls waiting on a dead tap port, and drains/flushes posted events.
  static func shutdown() {
    let hadActive = !items.isEmpty || FocusStealPreventer.shared.hasActiveTaps || SessionGuard.shared.hasActiveTap
    SessionGuard.shared.stop()
    releaseAll()
    guard hadActive else { return }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    // Synchronous round-trip to WindowServer to flush pending CGS event posts before exit.
    _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
  }

  /// The frontmost app and terminated apps, as the system announces each change.
  private static func watchFrontmost() {
    guard !watching else { return }
    watching = true
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
      let front = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
      if let front { FocusStealPreventer.shared.applicationActivated(front) }
      // The notification is delivered on the main thread, where this enumeration lives.
      MainActor.assumeIsolated { for focus in items.values { focus.frontmostChanged(active: focus.pid == front) } }
    }
    center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
      guard let terminated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
      FocusStealPreventer.shared.applicationTerminated(terminated)
      MainActor.assumeIsolated {
        SessionGuard.shared.clearIntervention(for: terminated)
        if let removed = items.removeValue(forKey: terminated) { removed.stop() }
      }
    }
  }
}

// MARK: - Global Escape Abort & User Takeover Detection

/// Guards active FreeSky actions and continuously monitors background-held apps against user Escape
/// emergency abort (`userStoppedSession`) and user takeover (`userIntervened`, with 150ms debounce).
///
/// Keeps a lightweight `.listenOnly` session event tap alive while an action is running OR while
/// any background `AppFocus` is held (when enabled by `UiConfig`), and tears it down completely when
/// no held apps remain or in `AppFocuses.shutdown()` so there is zero exit stall.
@MainActor
final class SessionGuard {
  static let shared = SessionGuard()

  /// Debounce window (in seconds) for coalescing real user input events into `userIntervened`.
  static let interventionDebounce: TimeInterval = 0.15

  private final class State: @unchecked Sendable {
    let lock = NSLock()
    var activePid: pid_t?
    var activeForeground = false
    var heldPids: Set<pid_t> = []
    var aborted = false
    /// Maps an intervened PID to its debounce deadline (`systemUptime`).
    var intervenedDeadlines: [pid_t: Double] = [:]
    var escEnabled = true
    var interventionEnabled = true
    var port: CFMachPort?
  }

  private let state = State()
  private var tap: CFMachPort?
  private var tapSource: CFRunLoopSource?
  private var retainedState: Unmanaged<State>?

  private init() {}

  var hasActiveTap: Bool { tap != nil }

  func isIntervened(pid: pid_t) -> Bool {
    state.lock.lock()
    defer { state.lock.unlock() }
    return state.intervenedDeadlines[pid] != nil
  }

  func updateHeldBackgroundPids(_ pids: Set<pid_t>) {
    state.lock.lock()
    state.heldPids = pids
    state.lock.unlock()
    reconcileTap()
  }

  func beginAction(pid: pid_t, foreground: Bool, config: UiConfig) throws {
    state.lock.lock()
    let deadline = state.intervenedDeadlines[pid]
    if deadline == nil {
      state.aborted = false
      state.activePid = pid
      state.activeForeground = foreground
      state.escEnabled = config.escToAbort
      state.interventionEnabled = config.detectUserIntervention
    }
    state.lock.unlock()
    if let deadline {
      let remaining = max(0.0, deadline - ProcessInfo.processInfo.systemUptime)
      throw FreeSkyError(
        .userIntervened,
        "The user interacted with the target app; call get_app_state to resume control.",
        details: ["pid": Int(pid), "requires_requery": true, "seconds_remaining": remaining]
      )
    }
    reconcileTap()
  }

  func check(pid: pid_t) throws {
    state.lock.lock()
    let isAborted = state.aborted
    let deadline = state.intervenedDeadlines[pid]
    state.lock.unlock()
    if isAborted {
      throw FreeSkyError(
        .userStoppedSession,
        "The user pressed Escape (or aborted FreeSky) to stop the active action.",
        details: ["pid": Int(pid)]
      )
    }
    if let deadline {
      let remaining = max(0.0, deadline - ProcessInfo.processInfo.systemUptime)
      throw FreeSkyError(
        .userIntervened,
        "The user took over the target app while FreeSky was controlling it; call get_app_state to resume.",
        details: ["pid": Int(pid), "requires_requery": true, "seconds_remaining": remaining]
      )
    }
  }

  func endAction() {
    state.lock.lock()
    state.activePid = nil
    state.activeForeground = false
    state.lock.unlock()
    reconcileTap()
  }

  func abortNow() {
    state.lock.lock()
    state.aborted = true
    state.lock.unlock()
    AppFocuses.releaseAll()
  }

  func clearIntervention(for pid: pid_t) {
    state.lock.lock()
    state.intervenedDeadlines.removeValue(forKey: pid)
    state.lock.unlock()
  }

  func stop() {
    state.lock.lock()
    state.activePid = nil
    state.activeForeground = false
    state.heldPids.removeAll()
    state.aborted = false
    state.intervenedDeadlines.removeAll()
    state.lock.unlock()
    stopTap()
  }

  private func reconcileTap() {
    state.lock.lock()
    let needForAction = state.activePid != nil && (state.escEnabled || state.interventionEnabled)
    let needForHeld = !state.heldPids.isEmpty && state.interventionEnabled
    state.lock.unlock()
    if needForAction || needForHeld {
      startTapIfNeeded()
    } else {
      stopTap()
    }
  }

  private func startTapIfNeeded() {
    guard tap == nil else { return }
    let mask: CGEventMask = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
      .reduce(0) { $0 | (1 << $1.rawValue) }
    let retained = Unmanaged.passRetained(state)
    guard let created = CGEvent.tapCreate(
      tap: .cgAnnotatedSessionEventTap,
      place: .headInsertEventTap,
      options: .listenOnly,
      eventsOfInterest: mask,
      callback: SessionGuard.tapCallback,
      userInfo: retained.toOpaque()
    ) else {
      retained.release()
      return
    }
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0) else {
      CGEvent.tapEnable(tap: created, enable: false)
      CFMachPortInvalidate(created)
      retained.release()
      return
    }
    state.lock.lock()
    state.port = created
    state.lock.unlock()
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    tap = created
    tapSource = source
    retainedState = retained
  }

  private func stopTap() {
    state.lock.lock()
    state.port = nil
    state.lock.unlock()
    if let tapSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
      CFRunLoopSourceInvalidate(tapSource)
      self.tapSource = nil
    }
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
      self.tap = nil
    }
    if let retainedState {
      retainedState.release()
      self.retainedState = nil
    }
  }

  /// Fast WindowServer hit-test for mouse clicks when `field(40)` is unset, skipping FreeSky's own
  /// overlay windows and avoiding slow AX IPC inside the event tap callback.
  nonisolated static func windowOwner(at point: CGPoint) -> pid_t? {
    let selfPid = getpid()
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }
    for info in list {
      guard let ownerPid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            ownerPid != selfPid,
            (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 < 20,
            (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.01,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.contains(point)
      else { continue }
      return ownerPid
    }
    return nil
  }

  private static let tapCallback: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    let state = Unmanaged<State>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      state.lock.lock()
      let port = state.port
      state.lock.unlock()
      if let port { CGEvent.tapEnable(tap: port, enable: true) }
      return Unmanaged.passUnretained(event)
    }
    // Ignore synthesized events from this or any other FreeSky process.
    guard !SynthesizedEvent.isOwnEvent(event) else { return Unmanaged.passUnretained(event) }

    state.lock.lock()
    let activePid = state.activePid
    let activeForeground = state.activeForeground
    let heldPids = state.heldPids
    let escEnabled = state.escEnabled
    let interventionEnabled = state.interventionEnabled
    state.lock.unlock()

    // Global Escape emergency abort (keycode 53 without Cmd/Ctrl/Opt), only while an action is active.
    if activePid != nil && escEnabled && type == .keyDown {
      let keycode = event.getIntegerValueField(.keyboardEventKeycode)
      let disallowed: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
      if keycode == 53 && event.flags.intersection(disallowed).isEmpty {
        state.lock.lock()
        state.aborted = true
        state.lock.unlock()
        Task { @MainActor in AppFocuses.releaseAll() }
        return Unmanaged.passUnretained(event)
      }
    }

    // Continuous user intervention detection on background-controlled / background-held apps.
    if interventionEnabled {
      var monitored = heldPids
      if let activePid, !activeForeground {
        monitored.insert(activePid)
      }
      guard !monitored.isEmpty else { return Unmanaged.passUnretained(event) }

      let targetPid = Int32(truncatingIfNeeded: event.getIntegerValueField(SynthesizedEvent.field(40)))
      let hitPid: pid_t?
      switch type {
      case .keyDown:
        if targetPid > 0 {
          hitPid = targetPid
        } else {
          hitPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
      case .leftMouseDown, .rightMouseDown, .otherMouseDown:
        if targetPid > 0 {
          hitPid = targetPid
        } else {
          hitPid = SessionGuard.windowOwner(at: event.location)
        }
      default:
        hitPid = nil
      }

      if let pid = hitPid, monitored.contains(pid) {
        if type == .keyDown && FocusStealPreventer.shared.isRedirecting(target: pid) {
          return Unmanaged.passUnretained(event)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let newDeadline = now + SessionGuard.interventionDebounce
        state.lock.lock()
        let priorDeadline = state.intervenedDeadlines[pid]
        let alreadyDebouncing = priorDeadline.map { now < $0 } ?? false
        state.intervenedDeadlines[pid] = newDeadline
        state.lock.unlock()
        if !alreadyDebouncing {
          Task { @MainActor in try? AppFocuses.existing(pid)?.deactivate(force: true) }
        }
      }
    }

    return Unmanaged.passUnretained(event)
  }
}
