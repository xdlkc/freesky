import AppKit
import Foundation

/// A tiny app for FreeSky's end-to-end check: a counter button, two text fields,
/// a checkbox, a scrolling log that says how far it is scrolled, and two buttons with which the app takes
/// the keyboard from the app in front and gives it back, the way input methods and agents do. Once its
/// window is on screen it prints
/// `{"pid": …, "window_id": …}` so the script can address it.
///
/// With `FIXTURE_TRACE` set to a file, the app also writes there what it is told: one JSON line per event
/// its window is sent, per change someone makes to the field's text, and per change of focus, each with
/// the time (`t`, seconds of system uptime) at which it was seen. Setting the text through Accessibility
/// shows as one whole replacement, typing as one per key.
final class FixtureController: NSWindowController, NSTextFieldDelegate {
  private var count = 0
  private let status = NSTextField(labelWithString: "count 0")
  private let scrolled = NSTextField(labelWithString: "scroll 0")
  private let field = NSTextField()
  private let secondField = NSTextField()

  init() {
    let window = FixtureWindow(
      contentRect: NSRect(x: 240, y: 240, width: 440, height: 280),
      styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    window.title = "FreeSky Fixture"
    super.init(window: window)

    let content = window.contentView!
    status.identifier = NSUserInterfaceItemIdentifier("status")
    status.frame = NSRect(x: 20, y: 230, width: 200, height: 24)
    content.addSubview(status)

    let button = NSButton(title: "Increment", target: self, action: #selector(increment))
    button.frame = NSRect(x: 20, y: 180, width: 140, height: 32)
    content.addSubview(button)

    // Taking the keyboard from the app in front without coming to the front: what the window server is
    // asked for by input methods, panels and agents, so that what FreeSky does with its notices can be
    // checked against the window server itself.
    for (title, action, x) in [("Steal keyboard", #selector(stealKeyboard), CGFloat(172)), ("Release keyboard", #selector(releaseKeyboard), CGFloat(304))] {
      let button = NSButton(title: title, target: self, action: action)
      button.frame = NSRect(x: x, y: 182, width: 124, height: 28)
      content.addSubview(button)
    }

    field.identifier = NSUserInterfaceItemIdentifier("entry")
    field.placeholderString = "Type here"
    field.frame = NSRect(x: 20, y: 140, width: 190, height: 24)
    field.delegate = self
    content.addSubview(field)
    // A second field: a click that moves the keyboard focus from one field to the other is seen
    // by which of the two is edited afterwards.
    secondField.identifier = NSUserInterfaceItemIdentifier("entry2")
    secondField.placeholderString = "Or here"
    secondField.frame = NSRect(x: 230, y: 140, width: 190, height: 24)
    secondField.delegate = self
    content.addSubview(secondField)

    let checkbox = NSButton(checkboxWithTitle: "Show log", target: nil, action: nil)
    checkbox.frame = NSRect(x: 20, y: 104, width: 140, height: 24)
    content.addSubview(checkbox)

    let scroll = NSScrollView(frame: NSRect(x: 20, y: 20, width: 400, height: 68))
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .legacy
    let log = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 68))
    log.isEditable = false
    log.string = (1...60).map { "log line \($0)" }.joined(separator: "\n")
    scroll.documentView = log
    content.addSubview(scroll)
    // How far the log is scrolled, in points: what the end-to-end check reads to tell a scroll that
    // reached the app from one that was merely posted.
    scrolled.identifier = NSUserInterfaceItemIdentifier("scrolled")
    scrolled.frame = NSRect(x: 170, y: 104, width: 250, height: 24)
    content.addSubview(scrolled)
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
      self?.scrolled.stringValue = "scroll \(Int(scroll.contentView.bounds.origin.y))"
      self?.trace("scroll", ["y": Int(scroll.contentView.bounds.origin.y)])
    }
  }

  // MARK: Trace

  /// What the app was told, for the input checks. Nothing in the handlers asks the input sources: that
  /// made synthesized typing stall on the system this was written on.
  private func trace(_ kind: String, _ fields: [String: Any]) {
    Trace.write(
      fields.merging(["event": kind, "t": ProcessInfo.processInfo.systemUptime, "active": NSApp.isActive, "keyWindow": window?.isKeyWindow ?? false, "main": window?.isMainWindow ?? false]) { _, new in new }
    )
  }

  /// What tells events apart: kind, window, and for the kinds that have them the key, the flags,
  /// the text, the position and the subtype. Each is read only for the kinds that have it: asked of
  /// any other kind, the app is stopped by an exception.
  private static func fields(_ event: NSEvent) -> [String: Any] {
    var fields: [String: Any] = ["type": Int(event.type.rawValue), "window": Int(event.windowNumber)]
    switch event.type {
    case .keyDown, .keyUp, .flagsChanged:
      fields["key"] = Int(event.keyCode)
      fields["flags"] = String(event.modifierFlags.rawValue, radix: 16)
      fields["chars"] = event.characters ?? ""
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .leftMouseDragged,
      .rightMouseDragged, .otherMouseDragged, .mouseMoved, .scrollWheel:
      fields["flags"] = String(event.modifierFlags.rawValue, radix: 16)
      fields["at"] = [Double(event.locationInWindow.x), Double(event.locationInWindow.y)]
      if event.type != .scrollWheel && event.type != .mouseMoved { fields["clicks"] = Int(event.clickCount) }
    case .appKitDefined, .systemDefined, .applicationDefined:
      fields["subtype"] = Int(event.subtype.rawValue)
    default:
      // The window server's notices about processes (type 21): which one it is about. Read from the event
      // itself, since asking the NSEvent for a subtype it does not have stops the app.
      if event.type.rawValue == 21, let cg = event.cgEvent {
        fields["subtype"] = Int(Int16(truncatingIfNeeded: cg.getIntegerValueField(CGEventField(rawValue: 64)!)))
        fields["about"] = Int(Int32(truncatingIfNeeded: cg.getIntegerValueField(CGEventField(rawValue: 73)!)))
      }
    }
    return fields
  }

  /// Every event the window is sent.
  fileprivate func sent(_ event: NSEvent) {
    trace("sent", Self.fields(event))
  }

  /// With `FIXTURE_SELFTEST` set: half a second into running, the app hands itself a key and a
  /// click for its window, directly (through the app's dispatch) and queued (for the event loop to
  /// hand out), and notes what is left in the queue after another half second. That shows what the
  /// dispatch does with such events before anything is posted from outside.
  private func selfTest() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      let windowNumber = self.window!.windowNumber
      let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: windowNumber, context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)
      let click = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 200, y: 140), modifierFlags: [], timestamp: 0, windowNumber: windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
      for (how, event) in [("direct key", key), ("direct mouse", click), ("queued key", key), ("queued mouse", click)] {
        if let event {
          self.trace("selfTest", ["what": how])
          if how.hasPrefix("direct") { NSApp.sendEvent(event) } else { NSApp.postEvent(event, atStart: false) }
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        while let left = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0), inMode: .default, dequeue: true) {
          self.trace("leftInQueue", Self.fields(left))
        }
        self.trace("selfTestDone", [:])
      }
    }
  }

  func watch() {
    trace("started", [:])
    let center = NotificationCenter.default
    center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      self?.trace("appDidBecomeActive", [:])
      // Which of the app's windows AppKit made key and main, once it has finished.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        self?.trace("windows", ["list": NSApp.windows.map { "\($0.windowNumber):\(type(of: $0)) key=\($0.isKeyWindow) main=\($0.isMainWindow) visible=\($0.isVisible) first=\($0.firstResponder.map { String(describing: type(of: $0)) } ?? "none")" }.joined(separator: " | ")])
      }
    }
    center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.trace("appDidResignActive", [:]) }
    center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in self?.trace("windowDidBecomeKey", [:]) }
    center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in self?.trace("windowDidResignKey", [:]) }
    for field in [field, secondField] {
      center.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { [weak self] _ in
        self?.trace("textChanged", ["value": field.stringValue, "field": field.identifier?.rawValue ?? "none"])
      }
    }
    // Asked of every event the event loop hands out, before the app routes it.
    NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
      self?.trace("monitor", Self.fields(event))
      return event
    }
    if ProcessInfo.processInfo.environment["FIXTURE_SELFTEST"] != nil { selfTest() }
  }

  // The field editor's delegate: asked before each change to the text being edited, which is how
  // typing and pasting into the field are told apart from setting its value from outside.
  func textView(_ textView: NSTextView, shouldChangeTextInRange range: NSRange, replacementString: String?) -> Bool {
    trace("replace", ["range": [range.location, range.length], "text": replacementString ?? ""])
    return true
  }

  /// The field being edited: the one that asked the field editor's delegate.
  private func fieldOf(_ textView: NSTextView) -> String {
    (textView.delegate as? NSUserInterfaceItemIdentification)?.identifier?.rawValue ?? "none"
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    trace("command", ["selector": NSStringFromSelector(selector)])
    return false
  }

  required init?(coder: NSCoder) { fatalError("not created from a nib") }

  @objc private func increment() {
    count += 1
    status.stringValue = "count \(count)"
    trace("increment", ["count": count])
  }

  /// Asks the window server to give this process the keyboard, whoever has it now. The app in front is
  /// told so by a notice that FreeSky may hold back; whether it was is read from that app's own trace.
  @objc private func stealKeyboard() {
    typealias Steal = @convention(c) (Int32, Int32) -> Int32
    let status = keyFocus("CPSStealKeyFocus").map { unsafeBitCast($0, to: Steal.self)(0, 0) } ?? -1
    trace("stealKeyboard", ["status": status])
  }

  /// Gives the keyboard back to the app it was taken from.
  @objc private func releaseKeyboard() {
    typealias Release = @convention(c) (Int32) -> Int32
    let status = keyFocus("CPSReleaseKeyFocus").map { unsafeBitCast($0, to: Release.self)(0) } ?? -1
    trace("releaseKeyboard", ["status": status])
  }

  private func keyFocus(_ name: String) -> UnsafeMutableRawPointer? {
    guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return nil }
    return dlsym(sky, name)
  }
}

/// The window of the fixture: what an app is sent goes through the window, so the window notes it.
final class FixtureWindow: NSWindow {
  override func sendEvent(_ event: NSEvent) {
    (windowController as? FixtureController)?.sent(event)
    super.sendEvent(event)
  }
}

private enum Trace {
  private static let path = ProcessInfo.processInfo.environment["FIXTURE_TRACE"]

  static func write(_ fields: [String: Any]) {
    guard let path, let data = try? JSONSerialization.data(withJSONObject: fields) else { return }
    guard let handle = FileHandle(forWritingAtPath: path) else {
      guard FileManager.default.createFile(atPath: path, contents: nil) else { return }
      return write(fields)
    }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data + Data("\n".utf8))
  }
}

let application = NSApplication.shared
application.setActivationPolicy(.regular)
let controller = FixtureController()
controller.showWindow(nil)
controller.watch()
DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
  let report: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "window_id": controller.window?.windowNumber ?? 0]
  if let data = try? JSONSerialization.data(withJSONObject: report) {
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
  }
}
// Paste and select all need an Edit menu: without one, Cmd+V reaches the app and does nothing.
let mainMenu = NSMenu()
let edit = NSMenuItem()
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
edit.submenu = editMenu
mainMenu.addItem(edit)
application.mainMenu = mainMenu
application.run()
