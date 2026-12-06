import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// One key of the keyboard layout that is selected, with the modifier state that types its character.
struct KeyPress: Equatable {
  var keyCode: CGKeyCode
  /// The modifier state as `UCKeyTranslate` takes it: `shiftKey`, `optionKey`, `controlKey` and `cmdKey`.
  var modifiers: UInt32
  /// What the key types.
  var string: String

  /// The same state as the flags of a keyboard event.
  var flags: CGEventFlags {
    var flags: CGEventFlags = []
    if modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
    if modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
    if modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
    if modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
    return flags
  }

  init(keyCode: CGKeyCode, modifiers: UInt32, string: String) {
    self.keyCode = keyCode
    self.modifiers = modifiers
    self.string = string
  }

  /// The key of a key press asked for by name: `CGEventFlags` as the flags of a keyboard event.
  init(keyCode: CGKeyCode, flags: CGEventFlags, string: String) {
    var modifiers: UInt32 = 0
    if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
    if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
    if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
    if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
    self.init(keyCode: keyCode, modifiers: modifiers, string: string)
  }
}

/// Which keys type a text under the keyboard layout that is selected: the table macOS consults
/// for a key press, read the other way round. A layout other than the US one has letters and
/// symbols on other keys, and characters a key types with Option; this finds them all.
enum KeyTranslation {
  /// A stretch of a text and what types it: keys of the layout, or text no key types (a Chinese
  /// character on a Latin layout), which goes as the text of its own event.
  enum Part: Equatable {
    case keys([KeyPress])
    case text(String)
  }

  /// The modifier states a key is tried with, in this order: none, Shift, Option, Shift+Option.
  /// Command and Control are left out on purpose: with Command a key is a menu shortcut, and with
  /// Control AppKit text views treat keys as Emacs editing bindings rather than characters.
  private static let modifierSets: [UInt32] = [
    0, UInt32(shiftKey), UInt32(optionKey), UInt32(shiftKey | optionKey),
  ]

  /// The character table of the selected keyboard layout, and the kind of keyboard in use.
  private struct Layout {
    var data: CFData
    var keyboardType: UInt32

    init?() {
      // Both calls hand out a reference that is released here.
      guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
      data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
      keyboardType = UInt32(LMGetKbdType())
    }
  }

  /// The keys that type `text`, in its order; a line feed is typed as Return. Text is read character
  /// by character, a composed character with what composes it.
  static func parts(for text: String) -> [Part] {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    guard !normalized.isEmpty else { return [] }
    guard let layout = Layout() else { return [.text(normalized)] }
    // The table lives as long as the input source's data, which is kept for this call.
    let table = unsafeBitCast(CFDataGetBytePtr(layout.data), to: UnsafePointer<UCKeyboardLayout>.self)
    var parts: [Part] = []
    // A text repeats letters many times over; each character is looked up once.
    var known: [UniChar: KeyPress?] = [:]
    for character in normalized {
      var presses: [KeyPress] = []
      for unit in character.utf16 {
        let wanted: UniChar = unit == 0x0A ? 0x0D : unit
        let press: KeyPress?
        if let found = known[wanted] {
          press = found
        } else {
          press = key(for: wanted, table: table, keyboardType: layout.keyboardType)
          known[wanted] = press
        }
        // A character is typed by keys or as its own text, never half of each.
        guard let press else {
          presses = []
          break
        }
        presses.append(press)
      }
      if presses.isEmpty {
        parts.append(.text(String(character)))
      } else if case .keys(let before)? = parts.last {
        parts[parts.count - 1] = .keys(before + presses)
      } else {
        parts.append(.keys(presses))
      }
    }
    return parts
  }

  /// The first key that types `character`, in the order of `modifierSets` and of the key codes.
  private static func key(for character: UniChar, table: UnsafePointer<UCKeyboardLayout>, keyboardType: UInt32) -> KeyPress? {
    for modifiers in modifierSets {
      for code: UInt16 in 0..<128 {
        var deadKeys: UInt32 = 0
        var actual = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        // Dead keys are rejected (`kUCKeyActionDown` leaves `deadKeys != 0` and `actual == 0`), so
        // accents/punctuation that act as dead keys fall back to unicode text carrying instead of
        // composing with the following letter.
        let status = UCKeyTranslate(
          table, code, UInt16(kUCKeyActionDown), modifiers >> 8, keyboardType, 0,
          &deadKeys, buffer.count, &actual, &buffer
        )
        // Require a single non-dead character output; first matching key wins.
        guard status == noErr, deadKeys == 0, actual == 1, buffer[0] == character else { continue }
        return KeyPress(keyCode: CGKeyCode(code), modifiers: modifiers, string: String(decoding: buffer[..<actual], as: UTF16.self))
      }
    }
    return nil
  }
}
