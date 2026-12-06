import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit

struct KeySpec {
  var code: CGKeyCode
  var flags: CGEventFlags
  /// Set when the key has no virtual key code, for example a single non-ASCII character.
  var unicode: String?
}

/// The selected keyboard layout or input method. An input method, a Chinese one for example,
/// takes the letters of synthesized keystrokes for itself, so text typed with the app in front
/// goes through a plain keyboard layout, and whatever was selected is put back afterwards.
enum KeyboardLayout {
  /// What became of asking for a plain layout: none was needed, one was selected (and the
  /// user's choice put back by `restore`), or it could not be done, with the reason.
  enum Outcome {
    case notNeeded
    case switched(restore: () -> Void)
    case impossible(String)
  }

  /// `kTISPropertyInputSourceType` tells a keyboard layout from an input method; the category does not.
  private static let layoutType = kTISTypeKeyboardLayout as String

  private static func string(_ source: TISInputSource, _ key: CFString) -> String? {
    // The property comes back as an untyped pointer to a CFString; a bridging cast, never a forced one.
    guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? String
  }

  /// Every enabled input source. Asked for without a filter: filtering by category returned
  /// nothing on the system this was written on, so the type is compared here instead.
  private static func sources(allInstalled: Bool = false) -> [TISInputSource] {
    (TISCreateInputSourceList(nil, allInstalled)?.takeRetainedValue() as? [TISInputSource]) ?? []
  }

  private static func isLayout(_ source: TISInputSource) -> Bool {
    string(source, kTISPropertyInputSourceType) == layoutType
  }

  private static func named(_ source: TISInputSource) -> String {
    string(source, kTISPropertyLocalizedName) ?? string(source, kTISPropertyInputSourceID) ?? "?"
  }

  /// The input method that is selected now, or nil when a plain keyboard layout is.
  static func selectedInputMethod() -> TISInputSource? {
    guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
    return isLayout(current) ? nil : current
  }

  /// The ABC layout, or else any enabled layout without an input method behind it. ABC is
  /// enabled when it is installed but switched off.
  private static func plainLayout() -> TISInputSource? {
    let enabled = sources().filter(isLayout)
    if let abc = enabled.first(where: { string($0, kTISPropertyInputSourceID) == "com.apple.keylayout.ABC" }) { return abc }
    if let any = enabled.first { return any }
    guard let abc = sources(allInstalled: true).first(where: { isLayout($0) && string($0, kTISPropertyInputSourceID) == "com.apple.keylayout.ABC" }),
          TISEnableInputSource(abc) == noErr else { return nil }
    return abc
  }

  /// Selects a plain layout for typing into the app in front, when an input method is selected.
  static func forTyping() -> Outcome {
    guard let current = selectedInputMethod() else { return .notNeeded }
    guard let plain = plainLayout() else { return .impossible("No plain keyboard layout such as ABC is installed.") }
    let status = TISSelectInputSource(plain)
    guard status == noErr else { return .impossible("macOS did not switch from \(named(current)) to \(named(plain)) (status \(status)).") }
    return .switched { _ = TISSelectInputSource(current) }
  }
}

/// xdotool-style key names ("Return", "super+c", "KP_0") translated to the
/// macOS virtual keys of a US keyboard layout.
enum Keys {
  /// The key of each character of the US layout, in the order of HIToolbox's Events.h
  /// (`kVK_ANSI_A` … `kVK_ANSI_Period`, 0x00–0x2F, without Return).
  private static let characters: [Character: CGKeyCode] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
    "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
    "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
    "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
    "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
    "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
  ]

  /// What Shift makes of a key.
  private static let shifted: [Character: Character] = [
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
    "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
  ]

  /// The xdotool names of the keys that type a symbol.
  private static let words: [String: Character] = [
    "minus": "-", "equal": "=", "bracketleft": "[", "bracketright": "]", "backslash": "\\", "semicolon": ";",
    "apostrophe": "'", "comma": ",", "period": ".", "slash": "/", "grave": "`", "plus": "+",
  ]

  private static let named: [String: (code: CGKeyCode, pad: Bool, function: Bool)] = [
    "return": (0x24, false, false), "enter": (0x24, false, false), "tab": (0x30, false, false),
    "space": (0x31, false, false), "backspace": (0x33, false, false), "escape": (0x35, false, false),
    "esc": (0x35, false, false), "delete": (0x75, false, false), "home": (0x73, false, false),
    "end": (0x77, false, false), "pageup": (0x74, false, false), "prior": (0x74, false, false),
    "page_up": (0x74, false, false), "pagedown": (0x79, false, false), "next": (0x79, false, false),
    "page_down": (0x79, false, false), "left": (0x7B, false, false), "right": (0x7C, false, false),
    "down": (0x7D, false, false), "up": (0x7E, false, false), "help": (0x72, false, false),
    "insert": (0x72, false, false), "capslock": (0x39, false, false), "contextmenu": (0x6E, false, false),
    "kp_enter": (0x4C, true, false), "kp_separator": (0x41, true, false), "kp_decimal": (0x41, true, false),
    "kp_multiply": (0x43, true, false), "kp_add": (0x45, true, false), "kp_plus": (0x45, true, false),
    "kp_clear": (0x47, true, false), "kp_divide": (0x4B, true, false), "kp_subtract": (0x4E, true, false),
    "kp_minus": (0x4E, true, false), "kp_equal": (0x51, true, false),
    "kp_0": (0x52, true, false), "kp_1": (0x53, true, false), "kp_2": (0x54, true, false),
    "kp_3": (0x55, true, false), "kp_4": (0x56, true, false), "kp_5": (0x57, true, false),
    "kp_6": (0x58, true, false), "kp_7": (0x59, true, false), "kp_8": (0x5B, true, false),
    "kp_9": (0x5C, true, false),
    "f1": (0x7A, false, true), "f2": (0x78, false, true), "f3": (0x63, false, true), "f4": (0x76, false, true),
    "f5": (0x60, false, true), "f6": (0x61, false, true), "f7": (0x62, false, true), "f8": (0x64, false, true),
    "f9": (0x65, false, true), "f10": (0x6D, false, true), "f11": (0x67, false, true), "f12": (0x6F, false, true),
    "f13": (0x69, false, true), "f14": (0x6B, false, true), "f15": (0x71, false, true), "f16": (0x6A, false, true),
    "f17": (0x40, false, true), "f18": (0x4F, false, true), "f19": (0x50, false, true), "f20": (0x5A, false, true),
    "shift_l": (0x38, false, false), "shift_r": (0x3C, false, false),
    "control_l": (0x3B, false, false), "control_r": (0x3E, false, false),
    "ctrl_l": (0x3B, false, false), "ctrl_r": (0x3E, false, false),
    "alt_l": (0x3A, false, false), "alt_r": (0x3D, false, false),
    "option_l": (0x3A, false, false), "option_r": (0x3D, false, false),
    "super_l": (0x37, false, false), "super_r": (0x36, false, false),
    "command_l": (0x37, false, false), "command_r": (0x36, false, false),
    "cmd_l": (0x37, false, false), "cmd_r": (0x36, false, false),
    "meta_l": (0x37, false, false), "meta_r": (0x36, false, false),
  ]

  /// Returns the modifier flag for a single trimmed, lowercased modifier token (Codex/X11/macOS names),
  /// or nil when `token` is not a modifier name.
  private static func modifierFlag(for token: String) -> CGEventFlags? {
    switch token {
    case "none":
      return []
    case "super", "super_l", "super_r", "cmd", "cmd_l", "cmd_r", "command", "command_l", "command_r", "meta", "meta_l", "meta_r", "win", "windows":
      return .maskCommand
    case "ctrl", "ctrl_l", "ctrl_r", "control", "control_l", "control_r":
      return .maskControl
    case "alt", "alt_l", "alt_r", "option", "option_l", "option_r", "opt":
      return .maskAlternate
    case "shift", "shift_l", "shift_r":
      return .maskShift
    case "fn", "function":
      return .maskSecondaryFn
    default:
      return nil
    }
  }

  static func flags(forModifiers text: String) throws -> CGEventFlags {
    var flags: CGEventFlags = []
    for raw in text.lowercased().split(separator: "+") {
      let modifier = raw.trimmingCharacters(in: .whitespaces)
      if modifier.isEmpty { continue }
      guard let flag = modifierFlag(for: modifier) else {
        throw FreeSkyError(
          "invalidArgument",
          "Unknown modifier '\(modifier)' in '\(text)'. Use super/cmd, ctrl, alt/option, shift or fn.",
          details: ["modifiers": text]
        )
      }
      flags.formUnion(flag)
    }
    return flags
  }

  /// Parses an optional Codex held-key expression (e.g. `"super"`, `"Control_L+Shift_L"`, `"a"`,
  /// `"shift+a"`) into modifier flags and an optional non-modifier key to hold around a click.
  static func resolveHeldKey(_ raw: String?) throws -> (flags: CGEventFlags, key: KeySpec?) {
    guard let raw else { return ([], nil) }
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return ([], nil) }
    if !trimmed.hasPrefix("+") && !trimmed.hasSuffix("+") {
      let tokens = trimmed.split(separator: "+", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
      if !tokens.isEmpty && tokens.allSatisfy({ modifierFlag(for: $0) != nil }) {
        var flags: CGEventFlags = []
        for token in tokens {
          if let flag = modifierFlag(for: token) { flags.formUnion(flag) }
        }
        return (flags, nil)
      }
    }
    let spec = try spec(raw)
    return (spec.flags, spec)
  }

  static func spec(_ name: String) throws -> KeySpec {
    if name == " " { return KeySpec(code: 0x31, flags: [], unicode: nil) }
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    var key = trimmed
    var modifiers = ""
    if trimmed == "+" {
      key = "+"
    } else if trimmed.hasSuffix("++") {
      key = "+"
      modifiers = String(trimmed.dropLast(2))
    } else if trimmed.hasSuffix("+") {
      let beforeLast = trimmed.dropLast().trimmingCharacters(in: .whitespaces)
      if beforeLast.hasSuffix("+") {
        key = "+"
        modifiers = String(beforeLast.dropLast())
      } else {
        throw FreeSkyError(
          "invalidArgument",
          "Trailing '+' in key '\(name)'. Use 'super++' or 'super+plus' for the '+' key.",
          details: ["key": name]
        )
      }
    } else if let separator = trimmed.lastIndex(of: "+"), separator != trimmed.startIndex {
      key = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
      modifiers = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
    }
    var flags = try flags(forModifiers: modifiers)
    let lowered = key.lowercased()
    if key.count == 1, key.unicodeScalars.contains(where: { $0.value > 126 }) {
      return KeySpec(code: 0, flags: flags, unicode: key)
    }
    // A character of the US layout as typed, or the xdotool name of a key that types a symbol.
    if key.count == 1, key != lowered, let code = characters[Character(lowered)] {
      flags.insert(.maskShift)
      return KeySpec(code: code, flags: flags, unicode: nil)
    }
    let typed = key.count == 1 ? Character(key) : words[lowered]
    if let typed, let code = characters[typed] {
      return KeySpec(code: code, flags: flags, unicode: nil)
    }
    if let typed, let base = shifted[typed], let code = characters[base] {
      flags.insert(.maskShift)
      return KeySpec(code: code, flags: flags, unicode: nil)
    }
    if let entry = named[lowered] {
      if entry.function { flags.insert(.maskSecondaryFn) }
      if entry.pad { flags.insert(.maskNumericPad) }
      return KeySpec(code: entry.code, flags: flags, unicode: nil)
    }
    throw FreeSkyError(
      "invalidArgument",
      "Unsupported key '\(name)'. Use xdotool-style names such as \"a\", \"Return\", \"Tab\", \"super+c\", \"Up\" or \"KP_0\".",
      details: ["key": name]
    )
  }
}

/// Synthesizes input. Events go to the target process so the app is operated
/// without bringing it to the front; `foreground` brings the app to the front first
/// and then sends global events, for apps that ignore background events. Nothing
/// is sent until the switch to the front is confirmed: a global event lands on
/// whichever app is frontmost.
@MainActor
enum Input {
  private enum MouseKind { case move, down, up, drag }
  enum Step { case event(CGEvent), pause(TimeInterval) }

  /// FIFO `@MainActor` async mutex used to serialize `paste` calls so concurrent pastes never
  /// clobber each other's system clipboard save/restore window.
  @MainActor
  private final class AsyncSerialMutex {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async throws -> T {
      if locked {
        await withCheckedContinuation { continuation in
          waiters.append(continuation)
        }
      } else {
        locked = true
      }
      defer {
        if !waiters.isEmpty {
          waiters.removeFirst().resume()
        } else {
          locked = false
        }
      }
      try Task.checkCancellation()
      return try await body()
    }
  }

  private static let pasteMutex = AsyncSerialMutex()

  /// Where events for the app in front come from: their own state, so that posting them leaves
  /// the state of the real keyboard and pointer as it was.
  private static let source: CGEventSource? = CGEventSource(stateID: .privateState)

  private static func mouseType(_ kind: MouseKind, _ button: CGMouseButton) -> CGEventType {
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

  private static func mouse(_ kind: MouseKind, _ button: CGMouseButton, _ point: CGPoint, flags: CGEventFlags) -> CGEvent? {
    guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType(kind, button), mouseCursorPosition: point, mouseButton: button) else { return nil }
    SynthesizedEvent.tag(event)
    event.flags = flags
    return event
  }

  private static func setUnicode(_ event: CGEvent, _ text: String) {
    let units = Array(text.utf16)
    units.withUnsafeBufferPointer { buffer in
      if let base = buffer.baseAddress {
        event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
      }
    }
  }

  /// The key behind each modifier flag. It is pressed before the event that needs the flag and released
  /// after it: a flag set on an event alone stays set for everything posted later, so the "w" of a text
  /// typed after Cmd+V would go out as Cmd+W.
  private static let modifierKeys: [(flag: CGEventFlags, code: CGKeyCode)] = [
    (.maskShift, 0x38), (.maskControl, 0x3B), (.maskAlternate, 0x3A), (.maskCommand, 0x37), (.maskSecondaryFn, 0x3F),
  ]

  /// A key going down or up with `flags`.
  private static func keyChange(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) -> CGEvent? {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
    SynthesizedEvent.tag(event)
    event.flags = flags
    return event
  }

  /// The steps of `body`, between the pressing and the releasing of the keys of the modifier flags in
  /// `flags`.
  private static func modified(_ flags: CGEventFlags, _ body: (CGEventFlags) -> [Step]) -> [Step] {
    let keys = modifierKeys.filter { flags.contains($0.flag) }
    var held: CGEventFlags = []
    var steps: [Step] = []
    for key in keys {
      held.insert(key.flag)
      if let down = keyChange(key.code, down: true, flags: held) { steps += [.event(down), .pause(0.02)] }
    }
    steps += body(flags)
    for key in keys.reversed() {
      held.remove(key.flag)
      if let up = keyChange(key.code, down: false, flags: held) { steps += [.event(up), .pause(0.02)] }
    }
    return steps
  }

  static func keySteps(_ spec: KeySpec, holdDuration: TimeInterval? = nil) -> [Step] {
    modified(spec.flags) { flags in
      guard let down = keyChange(spec.code, down: true, flags: flags), let up = keyChange(spec.code, down: false, flags: flags) else { return [] }
      for event in [down, up] {
        if let unicode = spec.unicode { setUnicode(event, unicode) }
      }
      var steps: [Step] = [.event(down), .pause(holdDuration ?? 0.02), .event(up)]
      // The keypad flag has no key that could release it, so the key is let go once more without it.
      if flags.contains(.maskNumericPad), let again = keyChange(spec.code, down: false, flags: flags.subtracting(.maskNumericPad)) {
        steps.append(.event(again))
      }
      return steps
    }
  }

  private static func clampedHoldDuration(_ duration: Double?) -> TimeInterval? {
    guard let duration, duration.isFinite, duration > 0 else { return nil }
    return min(10.0, duration)
  }

  /// Brings the app to the front and waits until it is active and stays active. A process that is not
  /// itself active cannot demand the switch, so the request goes through LaunchServices. An app that
  /// holds the front takes it back at once, so being active for a moment is not enough.
  static func bringToFront(_ app: NSRunningApplication) async -> Bool {
    if app.isActive {
      try? await Task.sleep(nanoseconds: 20_000_000)
      if app.isActive { return true }
    } else {
      // An app that still believes it is in front, from an earlier action in the background, does not
      // bring its windows forward when it is put there for real (measured on 2026-12-05: the click then
      // went to the window drawn over it). So it is told first what is true: that it is not in front.
      try? AppFocuses.existing(app.processIdentifier)?.deactivate(force: true)
      _ = await AppFocuses.activateAsync(app)
    }
    let deadline = Date().addingTimeInterval(1.0)
    while Date() < deadline {
      if app.isActive {
        try? await Task.sleep(nanoseconds: 150_000_000)
        if app.isActive { return true }
      } else {
        try? await Task.sleep(nanoseconds: 25_000_000)
      }
    }
    return false
  }

  /// Lets go of every modifier key. For when posting stops between the pressing and the releasing of
  /// one, which would otherwise leave it held, also for the user's own typing.
  private static func releaseModifiers() {
    for key in modifierKeys.reversed() {
      if let up = keyChange(key.code, down: false, flags: []) { up.post(tap: .cghidEventTap) }
    }
  }

  /// Whether an event is one of the keyboard: keys and the flags. Everything else FreeSky posts in the
  /// foreground is a pointer or a scroll event, which lands on a window.
  private static func isKey(_ event: CGEvent) -> Bool {
    event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged
  }

  /// Why pointer events meant for `app` stopped: something of another app, or nothing, is where they
  /// would land.
  private static func covered(_ app: NSRunningApplication, at point: CGPoint, by owner: pid_t?, eventsSent sent: Int?, of total: Int?) -> FreeSkyError {
    let name = owner.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "nothing"
    var details: [String: Any] = ["covering_app": name, "point": ["x": point.x, "y": point.y] as [String: Any]]
    if let owner { details["covering_pid"] = Int(owner) }
    let what = owner == nil ? "no window of it is drawn at the point" : "\(name)'s window is drawn over the point"
    var message: String
    if let sent, let total {
      details["events_sent"] = sent
      details["events_total"] = total
      message = "\(app.localizedName ?? "The app") is in front, but \(what) after \(sent) of \(total) events; nothing more was sent. "
    } else {
      message = "\(app.localizedName ?? "The app") is in front, but \(what); nothing was sent. "
    }
    return FreeSkyError("foregroundUnavailable", message + "Bring \(app.localizedName ?? "its")'s window to the front or move the other one aside, then try again.", details: details)
  }

  /// Why keys meant for `app` went nowhere: another app holds the front. A global event lands on
  /// whichever app is in front, so none is sent, or none more.
  private static func lostFront(_ app: NSRunningApplication?, eventsSent sent: Int?, of total: Int?) -> FreeSkyError {
    let target = app?.localizedName ?? "The app"
    let holder = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
    var details: [String: Any] = ["frontmost": holder]
    var message: String
    if let sent, let total {
      details["events_sent"] = sent
      details["events_total"] = total
      message = "\(target) lost the front to \(holder) after \(sent) of \(total) events; nothing more was sent. Check the app, then try again."
    } else {
      message = "macOS did not keep \(target) in the front: \(holder) took it back before anything was sent."
    }
    return FreeSkyError(
      "foregroundUnavailable",
      message + " Close or move aside the app that holds the front and try again, "
        + "or stay in the background: click by element_index uses an accessibility action.",
      details: details
    )
  }

  /// Posts the steps. With the app in front, keys go through a plain keyboard layout when an input
  /// method is selected, for as long as the posting lasts. What was done about the keyboard is
  /// returned for the result.
  ///
  /// In the background every event is posted to the app. With `activation`, the app is first made to
  /// believe it is in front (`AppFocus`), and `focus` says what was told: `active` when a notice was sent,
  /// `held` when the app believed it already and nothing was. A click keeps the belief, as Codex's
  /// per-app enforcer does; a key action takes it back after the keys, as Codex's enforcer of one
  /// keyboard action does, and finds the belief kept by an earlier click. Keys are the exception when
  /// another process serves the control with keyboard focus, and pointer events when another serves
  /// the control they are for, as a save panel's content: those go to that process, `keyProcess` or
  /// `pointerProcess`, in the window of the app that hosts it, and the result says so.
  private static func deliver(
    _ steps: [Step], pid: pid_t, foreground: Bool, keys: Bool = false, app: NSRunningApplication?, activation: Activation? = nil, keyProcess: pid_t? = nil,
    pointerProcess: pid_t? = nil, keeps: Bool = false
  ) async throws -> [String: Any] {
    var report: [String: Any] = [:]
    var restoreKeyboard: (() -> Void)?
    defer { restoreKeyboard?() }
    if foreground {
      let alreadyActive = app?.isActive == true
      guard let app, await bringToFront(app) else { throw lostFront(app, eventsSent: nil, of: nil) }
      if keys {
        switch KeyboardLayout.forTyping() {
        case .notNeeded: break
        case .switched(let restore):
          restoreKeyboard = restore
          report["keyboard_layout_switched"] = true
        case .impossible(let why):
          // The keys are still sent: whether the input method lets them through is for the app to show.
          report["hint"] = "An input method is selected, so it may take these keys for itself and the app may not get the text. "
            + "\(why) Select a plain keyboard layout such as ABC, or use paste."
        }
      }
      let settleNs: UInt64 = (alreadyActive && restoreKeyboard == nil) ? 20_000_000 : 150_000_000
      try? await Task.sleep(nanoseconds: settleNs)
    }
    // Snapshot the user's pre-action frontmost app and focused window for background z-order protection.
    let preActionFront = foreground ? nil : NSWorkspace.shared.frontmostApplication
    let preActionFrontPid = preActionFront?.processIdentifier
    let preActionFrontWindow = (preActionFrontPid != nil && preActionFrontPid != pid)
      ? WindowServerSPI.frontmostWindowElement(of: preActionFrontPid!) : nil
    let preActionFrontWindowId = preActionFrontWindow.flatMap(Ax.windowNumber(of:))

    // Codex's order: start WindowOrderingObserver + freeze WindowServer compositing around
    // synthetic activation + settle (for ALL actions including press/typeText/paste, never skipping
    // settle when `keeps == false`), and keep `AppFocus` held across consecutive background actions
    // until genuine user switch / intervention / shutdown so we never repeat titlebar clicks.
    if let activation, !foreground {
      let kept = AppFocuses.of(pid)
      let wasActive = kept.believesActive
      let needsFreeze = !kept.isActive && !kept.believesFocus
      kept.startWindowOrderingObserverIfNeeded()
      let (sent, putBack): (Bool, Bool)
      if needsFreeze {
        (sent, putBack) = try await WindowServerSPI.withFrozenUpdates {
          let sent = try kept.enforce(window: activation.window, point: activation.point)
          do {
            let putBack = try await settled(kept, app: app)
            return (sent, putBack)
          } catch {
            if !wasActive { try? kept.deactivate() }
            throw error
          }
        }
      } else {
        sent = try kept.enforce(window: activation.window, point: activation.point)
        do {
          putBack = try await settled(kept, app: app)
        } catch {
          if !wasActive { try? kept.deactivate() }
          throw error
        }
      }
      report["focus"] = sent ? "active" : "held"
      if putBack { report["user_window_put_back"] = true }
    }

    // Even when `activation == nil` (e.g. scroll or plain background click), guard z-order during
    // the action if `AppFocus` does not already have a continuous `WindowOrderingObserver` running.
    var scopedObserver: WindowOrderingObserver?
    if !foreground, let preActionFrontPid, preActionFrontPid != pid, AppFocuses.existing(pid)?.isObservingWindowOrder != true {
      let observer = WindowOrderingObserver(pid: pid)
      observer.start()
      scopedObserver = observer
    }
    defer { scopedObserver?.stop() }
    // The keys go to the process that serves the control with keyboard focus, which for an open or save
    // panel is another one.
    if let keyProcess, keyProcess != pid { report["keys_sent_to_other_process"] = Int(keyProcess) }
    if let pointerProcess, pointerProcess != pid { report["pointer_events_sent_to_other_process"] = Int(pointerProcess) }
    // A click on content another process serves, an open or save panel's, has that process make the
    // window key and bring the app to the front for real, as a click of the user's would (measured
    // 2026-12-05). Not Codex's: the app that was in front is put back there afterwards.
    let front = pointerProcess == nil || pointerProcess == pid || foreground
      ? nil : NSWorkspace.shared.frontmostApplication
    let started = ProcessInfo.processInfo.systemUptime
    let idle = idleSeconds()
    let events = steps.count { if case .event = $0 { return true } else { return false } }
    var sent = 0
    var pressedButton: CGMouseButton?
    var lastMousePoint = CGPoint.zero
    var backgroundMouseTemplate: (event: CGEvent, targetPid: pid_t, upType: CGEventType)?
    var pressedKeys: [(code: CGKeyCode, targetPid: pid_t)] = []
    var backgroundModifiersHeld = false
    let foregroundModifierCodes = Set(modifierKeys.map(\.code))

    func releaseHeldState() {
      if foreground {
        if let button = pressedButton {
          mouse(.up, button, lastMousePoint, flags: [])?.post(tap: .cghidEventTap)
          pressedButton = nil
        }
        for held in pressedKeys.reversed() {
          keyChange(held.code, down: false, flags: [])?.post(tap: .cghidEventTap)
        }
        pressedKeys.removeAll()
        if sent > 0 { releaseModifiers() }
      } else {
        if let template = backgroundMouseTemplate {
          if let up = template.event.copy() {
            up.type = template.upType
            up.flags = []
            up.setDoubleValueField(.mouseEventPressure, value: 0)
            SynthesizedEvent.post(up, to: template.targetPid)
          }
          backgroundMouseTemplate = nil
          pressedButton = nil
        }
        for held in pressedKeys.reversed() {
          if let up = SynthesizedEvent.keyEvent(held.code, down: false, flags: []) {
            SynthesizedEvent.post(up, to: held.targetPid)
          }
        }
        pressedKeys.removeAll()
        if backgroundModifiersHeld, let clear = SynthesizedEvent.flagsChanged([]) {
          SynthesizedEvent.post(clear, to: keyProcess ?? pid)
          backgroundModifiersHeld = false
        }
      }
    }

    for step in steps {
      do {
        try SessionGuard.shared.check(pid: pid)
      } catch {
        releaseHeldState()
        throw error
      }
      switch step {
      case .event(let event):
        if foreground {
          // Checked before every event: once the app is not in front any more, the event would be another app's.
          guard let app, app.isActive else {
            releaseHeldState()
            throw lostFront(app, eventsSent: sent, of: events)
          }
          // A pointer event goes to whatever is drawn at that point, so that has to be the app's own: an
          // app can be in front with another app's window over part of its window.
          if !isKey(event) {
            let owner = Apps.ownerOfHit(at: event.location)
            guard owner == app.processIdentifier else {
              releaseHeldState()
              throw covered(app, at: event.location, by: owner, eventsSent: sent, of: events)
            }
          }
          event.post(tap: .cghidEventTap)
          switch event.type {
          case .leftMouseDown: pressedButton = .left; lastMousePoint = event.location
          case .rightMouseDown: pressedButton = .right; lastMousePoint = event.location
          case .otherMouseDown: pressedButton = .center; lastMousePoint = event.location
          case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: lastMousePoint = event.location
          case .leftMouseUp, .rightMouseUp, .otherMouseUp: pressedButton = nil
          case .keyDown:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if !foregroundModifierCodes.contains(code) {
              pressedKeys.append((code: code, targetPid: pid))
            }
          case .keyUp:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if let idx = pressedKeys.lastIndex(where: { $0.code == code }) { pressedKeys.remove(at: idx) }
          default: break
          }
        } else {
          let targetPid = (isKey(event) ? keyProcess : pointerProcess) ?? pid
          SynthesizedEvent.post(event, to: targetPid)
          switch event.type {
          case .leftMouseDown:
            pressedButton = .left
            if let copy = event.copy() { backgroundMouseTemplate = (copy, targetPid, .leftMouseUp) }
          case .rightMouseDown:
            pressedButton = .right
            if let copy = event.copy() { backgroundMouseTemplate = (copy, targetPid, .rightMouseUp) }
          case .otherMouseDown:
            pressedButton = .center
            if let copy = event.copy() { backgroundMouseTemplate = (copy, targetPid, .otherMouseUp) }
          case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if let existing = backgroundMouseTemplate, let copy = event.copy() {
              backgroundMouseTemplate = (copy, existing.targetPid, existing.upType)
            }
          case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            pressedButton = nil
            backgroundMouseTemplate = nil
          case .keyDown:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            pressedKeys.append((code: code, targetPid: targetPid))
          case .keyUp:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if let idx = pressedKeys.lastIndex(where: { $0.code == code }) { pressedKeys.remove(at: idx) }
          case .flagsChanged:
            backgroundModifiersHeld = !event.flags.intersection(keyStateFlags).isEmpty
          default: break
          }
        }
        sent += 1
      case .pause(let seconds):
        var remaining = seconds
        while remaining > 0 {
          let slice = min(remaining, 0.05)
          do {
            try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            try SessionGuard.shared.check(pid: pid)
          } catch {
            releaseHeldState()
            throw error
          }
          remaining -= slice
        }
      }
    }
    // Posted events reach the app shortly after; leaving at once could outpace them, and an input
    // method put back too early would still take the keys it was switched away from.
    try? await Task.sleep(nanoseconds: restoreKeyboard == nil ? 50_000_000 : 200_000_000)
    // The app comes to the front for real a moment after the click, so one look is not enough: measured
    // 2026-12-05 on a save panel, the app was active when the command answered, and a single look 50 ms
    // after the click had not put the front back. The looks go on for a second, and stop at once when the
    // front is somewhere else than these two: that is the user's choice, not this click's doing.
    if let front, let app, front.processIdentifier != pid {
      let deadline = ProcessInfo.processInfo.systemUptime + 1.0
      while !(app.isActive || !front.isActive), ProcessInfo.processInfo.systemUptime < deadline {
        try? await Task.sleep(nanoseconds: 25_000_000)
      }
      // Only when the user touched nothing meanwhile: a front the user chose is the last word.
      if untouched(idleBefore: idle, idleAfter: idleSeconds(), elapsed: ProcessInfo.processInfo.systemUptime - started) {
        if app.isActive && !front.isActive {
          let putBack = await AppFocuses.activateAsync(front)
          if putBack { report["front_put_back"] = true }
        }
      }
    }
    // Post-action z-order guard for ALL background actions (press, typeText, paste, click, drag, scroll):
    // if the user's pre-action frontmost app was NOT `pid` and the user did not intervene, verify the
    // user's focused window is still above `pid`'s windows (raising it back if `pid` popped above it).
    if !foreground, let frontApp = preActionFront, let frontPid = preActionFrontPid, frontPid != pid, !SessionGuard.shared.isIntervened(pid: pid) {
      WindowServerSPI.suppressAttention(for: pid)
      let nowFrontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
      if nowFrontPid == pid, untouched(idleBefore: idle, idleAfter: idleSeconds(), elapsed: ProcessInfo.processInfo.systemUptime - started) {
        if !frontApp.activate(options: []) {
          _ = await AppFocuses.activateAsync(frontApp)
        }
        if let frontEl = WindowServerSPI.frontmostWindowElement(of: frontPid) ?? preActionFrontWindow {
          _ = AXUIElementPerformAction(frontEl, "AXRaise" as CFString)
        }
        report["front_put_back"] = true
      } else if nowFrontPid == frontPid {
        let frontEl = WindowServerSPI.frontmostWindowElement(of: frontPid) ?? preActionFrontWindow
        let frontWid = frontEl.flatMap(Ax.windowNumber(of:)) ?? preActionFrontWindowId
        if let frontEl, let frontWid {
          let onScreen = Settle.onScreen()
          var checkPids: [pid_t] = [pid]
          if let pointerProcess, pointerProcess != pid { checkPids.append(pointerProcess) }
          if let keyProcess, keyProcess != pid, !checkPids.contains(keyProcess) { checkPids.append(keyProcess) }
          if checkPids.contains(where: { Settle.covered(onScreen, user: frontWid, by: $0) }) {
            if AXUIElementPerformAction(frontEl, "AXRaise" as CFString) == .success {
              report["user_window_put_back"] = true
            }
          }
        }
      }
    }
    return report
  }

  /// How long ago the user last touched the keyboard or the pointer, as the system counts it. Nil when
  /// the system does not say.
  static func idleSeconds() -> TimeInterval? {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"), &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    let service = IOIteratorNext(iterator)
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    let property = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    return (property as? NSNumber).map { $0.doubleValue / 1_000_000_000 }
  }

  /// Whether the user touched nothing between two readings of how long ago they last did, `elapsed`
  /// seconds apart: the second is then the first and the time that passed, give or take a moment for
  /// the taking of the readings. What is not known counts as touched.
  static func untouched(idleBefore: TimeInterval?, idleAfter: TimeInterval?, elapsed: TimeInterval) -> Bool {
    guard let idleBefore, let idleAfter else { return false }
    return idleAfter >= idleBefore + elapsed - 0.02
  }

  /// What an action in the background does first when the app must believe it is active: the window
  /// its notice names, and where a click activates that window when the window says so.
  struct Activation {
    var window: SynthesizedEvent.Window?
    var point: CGPoint?
  }

  /// The flags of a key press that no key of the layout stands for: fn and the keypad. The rest is
  /// the modifier state of the key.
  private static let keyStateFlags: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

  /// The steps of one key press asked for by name.
  private static func pressSteps(_ spec: KeySpec, foreground: Bool, holdDuration: TimeInterval? = nil) -> [Step] {
    guard !foreground else { return keySteps(spec, holdDuration: holdDuration) }
    let press = KeyPress(keyCode: spec.code, flags: spec.flags, string: spec.unicode ?? "")
    let events = SynthesizedEvent.keys([press], flags: spec.flags.subtracting(keyStateFlags)).events
    guard let holdDuration else { return events.map(Step.event) }
    var steps: [Step] = []
    for event in events {
      steps.append(.event(event))
      if event.type == .keyDown {
        steps.append(.pause(holdDuration))
      }
    }
    return steps
  }

  static func press(
    pid: pid_t, _ spec: KeySpec, foreground: Bool, app: NSRunningApplication?, activation: Activation? = Activation(), keyProcess: pid_t? = nil,
    duration: Double? = nil
  ) async throws -> [String: Any] {
    let holdDuration = clampedHoldDuration(duration)
    // Keys go to an app that believes it is active: Codex sends each key action that way. AppKit
    // answers a shortcut through the menu only while the window is key.
    return try await deliver(
      pressSteps(spec, foreground: foreground, holdDuration: holdDuration),
      pid: pid, foreground: foreground, keys: true, app: app, activation: activation, keyProcess: keyProcess
    )
  }

  static func click(
    pid: pid_t, at point: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags, foreground: Bool, app: NSRunningApplication?,
    window target: SynthesizedEvent.Window? = nil, activation: Activation? = nil, pointerProcess: pid_t? = nil,
    heldKey: String? = nil, duration: Double? = nil
  ) async throws -> [String: Any] {
    let (heldFlags, heldSpec) = try Keys.resolveHeldKey(heldKey)
    let combinedFlags = flags.union(heldFlags)
    let holdDuration = clampedHoldDuration(duration)
    var steps: [Step] = []
    let totalClicks = max(1, min(count, 3))
    if foreground {
      if let move = mouse(.move, button, point, flags: []) { steps += [.event(move), .pause(0.05)] }
      steps += modified(combinedFlags) { flags in
        var clicks: [Step] = []
        if let heldSpec, let down = keyChange(heldSpec.code, down: true, flags: flags) {
          if let unicode = heldSpec.unicode { setUnicode(down, unicode) }
          clicks += [.event(down), .pause(0.02)]
        }
        for n in 1...totalClicks {
          guard let down = mouse(.down, button, point, flags: flags), let up = mouse(.up, button, point, flags: flags) else { continue }
          down.setIntegerValueField(.mouseEventClickState, value: Int64(n))
          up.setIntegerValueField(.mouseEventClickState, value: Int64(n))
          let downPause = (n == totalClicks ? holdDuration : nil) ?? 0.05
          clicks += [.event(down), .pause(downPause), .event(up), .pause(0.08)]
        }
        if let heldSpec {
          if let up = keyChange(heldSpec.code, down: false, flags: flags) {
            if let unicode = heldSpec.unicode { setUnicode(up, unicode) }
            clicks.append(.event(up))
          }
          if flags.contains(.maskNumericPad), let again = keyChange(heldSpec.code, down: false, flags: flags.subtracting(.maskNumericPad)) {
            clicks.append(.event(again))
          }
        }
        return clicks
      }
    } else {
      let modState = combinedFlags.intersection(keyStateFlags)
      if let heldSpec {
        if !modState.isEmpty, let flagsDown = SynthesizedEvent.flagsChanged(combinedFlags) {
          steps += [.event(flagsDown), .pause(0.02)]
        }
        if let down = SynthesizedEvent.keyEvent(heldSpec.code, down: true, flags: combinedFlags, text: heldSpec.unicode ?? "") {
          steps += [.event(down), .pause(0.02)]
        }
      }
      for n in 1...totalClicks {
        let pair = SynthesizedEvent.click(at: point, button: button, number: 2 * n - 1, count: n, flags: combinedFlags, window: target)
        let downPause = (n == totalClicks ? holdDuration : nil) ?? 0.02
        if pair.count == 2 {
          steps += [.event(pair[0]), .pause(downPause), .event(pair[1])]
        } else {
          steps += pair.map(Step.event)
        }
        if n < totalClicks { steps.append(.pause(0.05)) }
      }
      if let heldSpec {
        if let up = SynthesizedEvent.keyEvent(heldSpec.code, down: false, flags: combinedFlags, text: heldSpec.unicode ?? "") {
          steps += [.pause(0.02), .event(up)]
        }
        if !modState.isEmpty, let flagsUp = SynthesizedEvent.flagsChanged([]) {
          steps += [.pause(0.02), .event(flagsUp)]
        }
      }
    }
    var report = try await deliver(steps, pid: pid, foreground: foreground, app: app, activation: activation, pointerProcess: pointerProcess, keeps: true)
    placed(&report, process: pointerProcess, pid: pid, window: target)
    return ["method": foreground ? "mouse_foreground" : "mouse"].merging(report) { _, new in new }
  }

  static func drag(
    pid: pid_t, from start: CGPoint, to end: CGPoint, button: CGMouseButton, foreground: Bool, app: NSRunningApplication?,
    window target: SynthesizedEvent.Window? = nil, activation: Activation? = nil, pointerProcess: pid_t? = nil
  ) async throws -> [String: Any] {
    let make: (MouseKind, CGPoint) -> CGEvent? = { kind, point in
      guard !foreground else { return mouse(kind, button, point, flags: []) }
      let background: SynthesizedEvent.Kind
      switch kind {
      case .move: background = .move
      case .down: background = .down
      case .up: background = .up
      case .drag: background = .drag
      }
      return SynthesizedEvent.pointer(
        background, button: button, at: point, number: kind == .move ? 0 : 1, clicks: kind == .move ? 0 : 1, flags: [], window: target
      )
    }
    var steps: [Step] = []
    if let move = make(.move, start), let down = make(.down, start) {
      steps += [.event(move), .pause(0.05), .event(down), .pause(0.12)]
    }
    let segments = 14
    for step in 1...segments {
      let progress = Double(step) / Double(segments)
      let point = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
      if let event = make(.drag, point) {
        steps += [.event(event), .pause(0.016)]
      }
    }
    if let up = make(.up, end) {
      steps += [.pause(0.05), .event(up)]
    }
    var report = try await deliver(steps, pid: pid, foreground: foreground, app: app, activation: activation, pointerProcess: pointerProcess, keeps: true)
    placed(&report, process: pointerProcess, pid: pid, window: target)
    return ["method": foreground ? "mouse_foreground" : "mouse"].merging(report) { _, new in new }
  }

  /// Lets what telling an app it is in front started settle before a click follows, as Codex's
  /// `safelyEnforceActiveState(for:)` (`AppFocus.settle`). Says whether the window the user was in had
  /// to be put back in front.
  private static func settled(_ focus: AppFocus, app: NSRunningApplication?) async throws -> Bool {
    do {
      return try await focus.settle()
    } catch let failure as SettleFailure {
      throw unsettled(failure, app: app)
    } catch is CancellationError {
      throw FreeSkyError("actionFailed", "The action was stopped before its click was sent.")
    }
  }

  /// Why a click that needed the app to believe it is in front was not sent.
  static func unsettled(_ failure: SettleFailure, app: NSRunningApplication?) -> FreeSkyError {
    let name = app?.localizedName ?? "The app"
    let named = { (pid: pid_t?) in pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "another app" }
    switch failure {
    case .notQuiet:
      return FreeSkyError(
        "focusNotSettled",
        "\(name) was told it is in front, but for two seconds the app that is really in front kept being told of activations or gestures. "
          + "Nothing was sent. Try again when the Mac is idle.",
        details: ["reason": "not_quiet"]
      )
    case .frontChanged(let pid):
      return FreeSkyError(
        "focusNotSettled",
        "\(named(pid)) came to the front while \(name) was being told it is in front, so a click just then could have landed in a change. "
          + "Nothing was sent. Call get_app_state again, then retry.",
        details: ["reason": "front_changed"]
      )
    case .notRestored(let pid):
      return FreeSkyError(
        "focusNotSettled",
        "\(name) came to the front for real while it was being told it is in front, and \(named(pid)) could not be put back in front of it. "
          + "Nothing was sent.",
        details: ["reason": "front_not_restored"]
      )
    case .unreadable(let error):
      return FreeSkyError(
        "focusNotSettled",
        "Could not read or restore window focus while activating \(name) (AXError \(error.rawValue)). Nothing was sent.",
        details: ["reason": "ax_error", "ax_error": Int(error.rawValue)]
      )
    }
  }

  /// Makes the app believe it is in front and keeps it so, for an action that needs the belief and is
  /// neither a click nor a key action: giving an element keyboard focus, selecting text in it. What
  /// that starts is let settle first, as Codex's `focusFieldIfNeeded` and `select` do. Says whether the
  /// app was told it became active.
  static func believe(pid: pid_t, window: SynthesizedEvent.Window?, point: CGPoint?) async throws -> Bool {
    let focus = AppFocuses.of(pid)
    let wasActive = focus.believesActive
    let needsFreeze = !focus.isActive && !focus.believesFocus
    focus.startWindowOrderingObserverIfNeeded()
    if needsFreeze {
      return try await WindowServerSPI.withFrozenUpdates {
        let sent = try focus.enforce(window: window, point: point)
        do {
          _ = try await settled(focus, app: nil)
        } catch {
          if !wasActive { try? focus.deactivate() }
          throw error
        }
        return sent
      }
    }
    let sent = try focus.enforce(window: window, point: point)
    do {
      _ = try await settled(focus, app: nil)
    } catch {
      if !wasActive { try? focus.deactivate() }
      throw error
    }
    return sent
  }

  static func scroll(
    pid: pid_t, at point: CGPoint, direction: String, lines: Int, foreground: Bool, app: NSRunningApplication?, window target: SynthesizedEvent.Window? = nil,
    pointerProcess: pid_t? = nil
  ) async throws -> [String: Any] {
    let vertical: Int32, horizontal: Int32
    switch direction {
    case "up": (vertical, horizontal) = (1, 0)
    case "down": (vertical, horizontal) = (-1, 0)
    case "left": (vertical, horizontal) = (0, 1)
    default: (vertical, horizontal) = (0, -1)
    }
    var steps: [Step] = []
    if foreground {
      if let event = mouse(.move, .left, point, flags: []) { steps += [.event(event), .pause(0.05)] }
    } else if let event = SynthesizedEvent.pointer(.move, button: .left, at: point, number: 0, clicks: 0, flags: [], window: target) {
      steps += [.event(event), .pause(0.05)]
    }
    // Large distances arrive in small bursts so the app applies every increment.
    var remaining = max(1, lines)
    while remaining > 0 {
      let chunk = Int32(min(remaining, 10))
      remaining -= Int(chunk)
      if foreground {
        if let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(vertical) * chunk, wheel2: Int32(horizontal) * chunk, wheel3: 0) {
          SynthesizedEvent.tag(event)
          event.location = point
          steps += [.event(event)]
        }
      } else if let event = SynthesizedEvent.scroll(at: point, vertical: Int32(vertical) * chunk, horizontal: Int32(horizontal) * chunk, window: target) {
        steps += [.event(event)]
      }
    }
    var report = try await deliver(steps, pid: pid, foreground: foreground, app: app, pointerProcess: pointerProcess)
    placed(&report, process: pointerProcess, pid: pid, window: target)
    return report
  }

  /// Says in the result which window the events of another process were placed in, when they were.
  private static func placed(_ report: inout [String: Any], process: pid_t?, pid: pid_t, window: SynthesizedEvent.Window?) {
    guard let process, process != pid, let window else { return }
    report["events_window"] = Int(window.id)
  }

  /// Text as events that carry it: a key that is not pressed types nothing of its own. Each event
  /// carries up to eight UTF-16 units and never splits a character.
  private static func carrying(_ units: [UInt16]) -> [Step] {
    var steps: [Step] = []
    var start = 0
    while start < units.count {
      var end = min(start + 8, units.count)
      // Never split a UTF-16 surrogate pair across two events.
      if end < units.count, end > start + 1, UTF16.isLeadSurrogate(units[end - 1]) {
        end -= 1
      }
      let chunk = Array(units[start..<end])
      guard
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
      else { break }
      for event in [down, up] {
        SynthesizedEvent.tag(event)
        // The flags of the event source are whoever holds a modifier key now; this types text, not a shortcut.
        event.flags = []
        chunk.withUnsafeBufferPointer { buffer in
          if let base = buffer.baseAddress {
            event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
          }
        }
      }
      steps += [.event(down), .event(up)]
      start = end
    }
    return steps
  }

  /// The steps of typing `text` with the app in front: every character as the text of its own event,
  /// a line feed as Return and a tab as Tab.
  private static func carried(_ text: String) -> [Step] {
    var steps: [Step] = []
    var pending = ""
    func flush() {
      steps += carrying(Array(pending.utf16))
      pending = ""
    }
    for scalar in text.unicodeScalars {
      if scalar == "\n" || scalar == "\t" {
        flush()
        if let spec = try? Keys.spec(scalar == "\n" ? "Return" : "Tab") {
          steps += keySteps(spec)
          steps.append(.pause(0.02))
        }
      } else {
        if pending.utf16.count + scalar.utf16.count > 8 { flush() }
        pending.unicodeScalars.append(scalar)
        if pending.utf16.count >= 8 { flush() }
      }
    }
    flush()
    return steps
  }

  static func typeText(
    pid: pid_t, _ text: String, foreground: Bool, app: NSRunningApplication?, activation: Activation? = Activation(), keyProcess: pid_t? = nil
  ) async throws -> [String: Any] {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    var steps: [Step] = []
    if foreground {
      steps = carried(normalized)
    } else {
      // The keys of the selected layout, in the order of the text; what no key types is carried.
      for part in KeyTranslation.parts(for: normalized) {
        switch part {
        case .keys(let presses): steps += SynthesizedEvent.keys(presses).events.map(Step.event)
        case .text(let own): steps += carrying(Array(own.utf16))
        }
      }
    }
    return try await deliver(steps, pid: pid, foreground: foreground, keys: true, app: app, activation: activation, keyProcess: keyProcess)
  }

  /// Converts Markdown text into RTF and HTML data representations for rich paste, preserving
  /// newlines and applying AppKit font/strikethrough attributes for inline emphasis, code, and links.
  private static func renderMarkdownForPaste(_ text: String) -> (rtf: Data?, html: Data?) {
    var options = AttributedString.MarkdownParsingOptions()
    options.interpretedSyntax = .inlineOnlyPreservingWhitespace
    let base: NSAttributedString
    if let parsed = try? NSAttributedString(markdown: Data(text.utf8), options: options, baseURL: nil) {
      let mutable = NSMutableAttributedString(attributedString: parsed)
      let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
      let fontManager = NSFontManager.shared
      let intentKey = NSAttributedString.Key(rawValue: "NSInlinePresentationIntent")
      mutable.enumerateAttribute(intentKey, in: NSRange(location: 0, length: mutable.length)) { value, range, _ in
        guard let bits = value as? UInt else { return }
        let intent = InlinePresentationIntent(rawValue: bits)
        var font = baseFont
        if intent.contains(.code) {
          font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        if intent.contains(.stronglyEmphasized) {
          font = fontManager.convert(font, toHaveTrait: .boldFontMask)
        }
        if intent.contains(.emphasized) {
          font = fontManager.convert(font, toHaveTrait: .italicFontMask)
        }
        mutable.addAttribute(.font, value: font, range: range)
        if intent.contains(.strikethrough) {
          mutable.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
      }
      base = mutable
    } else {
      base = NSAttributedString(string: text)
    }
    let range = NSRange(location: 0, length: base.length)
    let rtf = try? base.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    let html = try? base.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.html])
    return (rtf, html)
  }

  /// Puts `text` on the system pasteboard, presses Cmd+V and puts the user's previous clipboard back.
  /// Serialized via `pasteMutex` so concurrent paste requests never clobber each other's clipboard state.
  static func paste(
    pid: pid_t, _ text: String, format: String, foreground: Bool, app: NSRunningApplication?, activation: Activation? = Activation(), keyProcess: pid_t? = nil
  ) async throws -> [String: Any] {
    enum PasteFormat { case text, html, markdown }
    let kind: PasteFormat
    switch format.trimmingCharacters(in: .whitespaces).lowercased() {
    case "text", "txt", "plain": kind = .text
    case "html": kind = .html
    case "md", "markdown": kind = .markdown
    default: throw FreeSkyError("invalidArgument", "format must be \"text\", \"md\", or \"html\".")
    }
    return try await pasteMutex.withLock {
      let pasteboard = NSPasteboard.general
      let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).compactMap { item in
        var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
        for kind in item.types {
          if let data = item.data(forType: kind) { dataByType[kind] = data }
        }
        return dataByType.isEmpty ? nil : dataByType
      }
      pasteboard.clearContents()
      switch kind {
      case .text:
        pasteboard.setString(text, forType: .string)
      case .html:
        pasteboard.setString(text, forType: .html)
      case .markdown:
        let rendered = renderMarkdownForPaste(text)
        let item = NSPasteboardItem()
        if let rtf = rendered.rtf { item.setData(rtf, forType: .rtf) }
        if let html = rendered.html { item.setData(html, forType: .html) }
        item.setString(text, forType: .string)
        _ = pasteboard.writeObjects([item])
      }
      let written = pasteboard.changeCount
      func restorePasteboard() {
        guard pasteboard.changeCount == written else { return }
        pasteboard.clearContents()
        if !savedItems.isEmpty {
          let restored: [NSPasteboardItem] = savedItems.map { dataByType in
            let item = NSPasteboardItem()
            for (kind, data) in dataByType { item.setData(data, forType: kind) }
            return item
          }
          _ = pasteboard.writeObjects(restored)
        }
      }
      var restored = false
      defer { if !restored { restorePasteboard() } }
      // Look up the key that types 'v' on the active layout so Cmd+V works on non-QWERTY layouts too.
      let pasteSpec: KeySpec
      if case .keys(let presses)? = KeyTranslation.parts(for: "v").first, let vKey = presses.first {
        pasteSpec = KeySpec(code: vKey.keyCode, flags: .maskCommand, unicode: nil)
      } else {
        pasteSpec = try Keys.spec("super+v")
      }
      let report = try await deliver(pressSteps(pasteSpec, foreground: foreground), pid: pid, foreground: foreground, keys: true, app: app, activation: activation, keyProcess: keyProcess)
      // The app reads the pasteboard shortly after the keystroke; wait before restoring it.
      try? await Task.sleep(nanoseconds: 600_000_000)
      restorePasteboard()
      restored = true
      return report
    }
  }
}
