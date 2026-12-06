import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Events for one action, made for one app and posted into that app's event stream. Nothing here
/// reaches the window server's own input: the pointer stays where it is, the front app keeps the
/// keyboard, and the app is told what it would be told on the way.
struct SynthesizedEvent {
  var events: [CGEvent] = []

  /// Magic value written into `.eventSourceUserData` on every CGEvent synthesized by FreeSky so
  /// multi-process FreeSky instances (e.g. CLI + `FreeSky.app` worker) never mistake each other's
  /// synthesized events for real user input in `clickWatch`, `SessionGuard`, or `FocusStealPreventer`.
  static let magicUserData: Int64 = 0x4652_534B_4653_5901

  /// Tags `event` with FreeSky's cross-process magic user-data marker.
  @inline(__always)
  static func tag(_ event: CGEvent) {
    event.setIntegerValueField(.eventSourceUserData, value: magicUserData)
  }

  /// Whether `event` was synthesized by this or another FreeSky process.
  @inline(__always)
  static func isOwnEvent(_ event: CGEvent) -> Bool {
    event.getIntegerValueField(.eventSourceUserData) == magicUserData
      || event.getIntegerValueField(field(41)) == Int64(getpid())
  }

  /// Where synthesized events come from: the state of the real keyboard and pointer. An event made
  /// from it looks to the app like one the user produced.
  static let source: CGEventSource? = CGEventSource(stateID: .hidSystemState)

  /// Posts `event` to the app, stamped with the time of posting and FreeSky's magic user-data tag:
  /// an event that is not stamped is older than anything the app has seen.
  static func post(_ event: CGEvent, to pid: pid_t) {
    tag(event)
    event.timestamp = mach_absolute_time()
    event.postToPid(pid)
  }

  // MARK: Keys

  /// The flags that are a held modifier key. Caps Lock is a state, not a key; fn and the keypad say which key it is.
  private static let modifierFlags: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

  /// The modifier flags as the app last saw them from real input. The event source would tell, but
  /// asking it has been seen never to answer in a process without windows, so nothing is assumed held:
  /// the flags are set before the keys and cleared after them.
  private static let heldModifiers: CGEventFlags = []

  /// Key presses as a keyboard sends them. The modifier keys themselves are not pressed: the app
  /// is told that they are held, then gets the keys that need them, then is told what is really
  /// held, so nothing stays held for the keys that follow or for what the user types next.
  /// - Parameters:
  ///   - presses: The keys, in order. One event pair each; neighbours with other modifiers are
  ///     sent between changes of the held modifiers.
  ///   - flags: Modifier flags for all of them that no key of the layout stands for, fn and the keypad.
  ///   - strings: The text each key types, in place of what its key types on the layout.
  static func keys(_ presses: [KeyPress], flags extra: CGEventFlags = [], strings: [String] = []) -> SynthesizedEvent {
    var event = SynthesizedEvent()
    var start = 0
    while start < presses.count {
      let wanted = presses[start].flags.union(extra)
      var end = start
      // A stretch of keys that all go with the same held modifiers.
      while end < presses.count, presses[end].flags.union(extra) == wanted { end += 1 }
      let change = wanted.intersection(modifierFlags) != heldModifiers
      let modifierCode = primaryModifierKeyCode(wanted)
      if change, let down = modifierChange(wanted, keyCode: modifierCode) { event.events.append(down) }
      for index in start..<end {
        event.events += keyPress(presses[index].keyCode, flags: wanted, text: index < strings.count ? strings[index] : presses[index].string)
      }
      if change, let up = modifierChange(heldModifiers, keyCode: modifierCode) { event.events.append(up) }
      start = end
    }
    return event
  }

  /// A single key event going down or up with `flags`, optionally carrying Unicode `text`.
  static func keyEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String = "") -> CGEvent? {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
    tag(event)
    event.flags = flags
    let units = Array(text.utf16)
    units.withUnsafeBufferPointer { buffer in
      if let base = buffer.baseAddress, !buffer.isEmpty {
        event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
      }
    }
    return event
  }

  /// A key going down and up with `flags`, typing `text` when it has one.
  private static func keyPress(_ code: CGKeyCode, flags: CGEventFlags, text: String) -> [CGEvent] {
    [true, false].compactMap { down in
      keyEvent(code, down: down, flags: flags, text: text)
    }
  }

  private static func primaryModifierKeyCode(_ flags: CGEventFlags) -> CGKeyCode {
    if flags.contains(.maskCommand) { return 0x37 }
    if flags.contains(.maskShift) { return 0x38 }
    if flags.contains(.maskAlternate) { return 0x3A }
    if flags.contains(.maskControl) { return 0x3B }
    if flags.contains(.maskSecondaryFn) { return 0x3F }
    return 0
  }

  /// A change of the held modifier keys, without a key: the event a keyboard sends when a modifier
  /// key alone goes down or up.
  static func flagsChanged(_ flags: CGEventFlags, keyCode: CGKeyCode? = nil) -> CGEvent? {
    modifierChange(flags, keyCode: keyCode ?? primaryModifierKeyCode(flags))
  }

  private static func modifierChange(_ flags: CGEventFlags, keyCode: CGKeyCode = 0) -> CGEvent? {
    guard let event = CGEvent(source: source) else { return nil }
    tag(event)
    event.type = .flagsChanged
    event.flags = flags
    if keyCode != 0 { event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode)) }
    return event
  }

  // MARK: Pointer

  /// `CGEventSetWindowLocation`: where in its window an event is. Not in the SDK, so looked up at run time.
  private typealias SetWindowLocation = @convention(c) (CGEvent?, CGPoint) -> Void
  private static let setWindowLocation = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation").map {
    unsafeBitCast($0, to: SetWindowLocation.self)
  }

  /// A field of an event that the SDK does not name.
  static func field(_ raw: UInt32) -> CGEventField { CGEventField(rawValue: raw) ?? .mouseEventNumber }

  /// Where `point` is in the window, the way the event carries it.
  static func inWindow(_ point: CGPoint, window: CGRect) -> CGPoint {
    CGPoint(x: point.x - window.minX, y: point.y - window.minY)
  }

  /// The window the events of an action belong to, and its frame on screen.
  struct Window {
    var id: UInt32
    var frame: CGRect
  }

  /// The window of an annotated event, as the window server notes it in a field the SDK does not name.
  private static let annotatedWindow = CGEventField(rawValue: 0x435F4154) ?? .mouseEventNumber

  /// Says of `event` that it happens at `point` in `window`: which window it belongs to, and where
  /// in the window. An app in the background finds the window by that and not by where the pointer
  /// is, which is somewhere else; without it the event names no window and AppKit drops it.
  static func place(_ event: CGEvent, at point: CGPoint, window: Window?) {
    guard let window else { return }
    for member in [annotatedWindow, field(51), field(91), field(92)] {
      event.setIntegerValueField(member, value: Int64(window.id))
    }
    setWindowLocation?(event, inWindow(point, window: window.frame))
  }

  /// The event type of a button: `down` and `up` for a click, `drag` while it is held and the pointer moves.
  private static func pointerType(_ kind: Kind, _ button: CGMouseButton) -> CGEventType {
    switch (kind, button) {
    case (.down, .right): return .rightMouseDown
    case (.down, .center): return .otherMouseDown
    case (.down, _): return .leftMouseDown
    case (.up, .right): return .rightMouseUp
    case (.up, .center): return .otherMouseUp
    case (.up, _): return .leftMouseUp
    case (.drag, .right): return .rightMouseDragged
    case (.drag, .center): return .otherMouseDragged
    case (.drag, _): return .leftMouseDragged
    case (.move, _): return .mouseMoved
    }
  }

  enum Kind { case move, down, up, drag }

  /// A pointer event at `point` on screen, numbered `number` in its click. With a window the event
  /// carries where in the window it is; without one it is at `point` on screen.
  static func pointer(_ kind: Kind, button: CGMouseButton, at point: CGPoint, number: Int64, clicks: Int64, flags: CGEventFlags, window: Window?) -> CGEvent? {
    let at = window.map { inWindow(point, window: $0.frame) } ?? point
    guard let event = CGEvent(mouseEventSource: source, mouseType: pointerType(kind, button), mouseCursorPosition: at, mouseButton: button) else { return nil }
    tag(event)
    event.flags = flags
    event.setIntegerValueField(.mouseEventNumber, value: number)
    event.setIntegerValueField(.mouseEventClickState, value: clicks)
    event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
    event.setDoubleValueField(.mouseEventPressure, value: kind == .up ? 0 : 1)
    event.setIntegerValueField(field(7), value: 3)
    place(event, at: point, window: window)
    return event
  }

  /// One click of `count` at `point`: `number` is 1, 3, 5…, as the window server numbers the down
  /// and up of a double click in a row.
  static func click(at point: CGPoint, button: CGMouseButton, number: Int, count: Int, flags: CGEventFlags, window: Window?) -> [CGEvent] {
    [.down, .up].compactMap { kind in
      pointer(kind, button: button, at: point, number: Int64(number), clicks: Int64(count), flags: flags, window: window)
    }
  }

  /// A turn of the scroll wheel at `point`: `vertical` and `horizontal` are lines, positive away
  /// from the user and to the right.
  static func scroll(at point: CGPoint, vertical: Int32, horizontal: Int32, window: Window?) -> CGEvent? {
    guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return nil }
    tag(event)
    event.location = point
    // The flags of the event source are whoever holds a modifier key now, and a modifier turns a scroll.
    event.flags = []
    event.setIntegerValueField(field(7), value: 3)
    place(event, at: point, window: window)
    return event
  }

  // MARK: Notifications

  private static func notification(_ subtype: Int16, window: UInt32 = 0, flags: NSEvent.ModifierFlags = []) throws -> CGEvent {
    guard
      let event = NSEvent.otherEvent(
        with: .appKitDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: Int(window), context: nil, subtype: subtype, data1: 0, data2: 0
      ),
      let cgEvent = event.cgEvent
    else {
      throw FreeSkyError("actionFailed", "macOS did not make the notification of subtype \(subtype).")
    }
    tag(cgEvent)
    return cgEvent
  }

  /// Tells the app that it became active (`NSApplicationActivatedEventType`), in Codex's form: a notice
  /// that names `window` carries Control and Option; one without a window names none and carries no
  /// modifier, and the app makes its main window the key window. Either way the control that has
  /// keyboard focus keeps it. Keys, a shortcut through the menu and a click on a text view are then
  /// taken as they are by an app in front; the window server is not told, so the app that is really
  /// in front keeps the front.
  static func appActivated(window: Window?) throws -> CGEvent {
    try notification(1, window: window?.id ?? 0, flags: window == nil ? [] : [.control, .option])
  }

  /// Tells the app that it stopped being active (`NSApplicationDeactivatedEventType`), so that it is
  /// back in the background's state for what the user does next.
  static func appDeactivated() throws -> CGEvent {
    try notification(2)
  }

  /// Tells the app that the keyboard is its again (`kCPSNotifyKeyFocusReturned`): the notice the window
  /// server sends a process whose key focus comes back to it, which AppKit answers by taking the key
  /// focus without a window of its own being brought forward. For an app that believes it is active
  /// and was told since that the keyboard was taken from it.
  static func keyFocusReturned() throws -> CGEvent {
    guard
      let type = NSEvent.EventType(rawValue: 21),
      let event = NSEvent.otherEvent(
        with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        subtype: Int16(bitPattern: UInt16(0x8000)), data1: 0, data2: 0
      ),
      let cgEvent = event.cgEvent
    else {
      throw FreeSkyError("actionFailed", "macOS did not make the notice that the keyboard came back.")
    }
    tag(cgEvent)
    return cgEvent
  }

  /// Where a click activates `window`, in screen coordinates, for a window that says so through
  /// `AXActivationPoint`. Nil for every other window.
  static func activationPoint(of window: AXUIElement) -> CGPoint? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(window, "AXActivationPoint" as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgPoint, &point) ? point : nil
  }
}
