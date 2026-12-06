import AppKit

/// Where the pointer events of an action at a point go: Codex's rule for
/// `target(forMouseEventAt:with:)`, read from its binary. Events go to the process that serves what is
/// at the point, in the window of the app that hosts it, and an app's own window has to be the one a
/// click there would reach.
enum Pointer {
  /// A process, and the window its events name.
  struct Target: Equatable {
    var pid: pid_t
    var window: UInt32
  }

  /// What was found at the point. Each fact is read separately; the rule itself asks nothing.
  struct Facts: Equatable {
    var app: pid_t
    /// Whether the app is Safari, whose content is served by a process of its own.
    var safari: Bool
    /// The window of the app the point lies in: the process that serves it, and its number.
    var window: Target?
    /// Whether the app's tree has an element at the point.
    var element: Bool
    /// The other process that serves that element, or its first child, with the window of the app that
    /// hosts it.
    var served: Target?
    /// The same two for the element the whole screen has at the point.
    var wideElement: Bool
    var wideServed: Target?
    /// Whether the window is the one the window server gives a click at the point to.
    var frontmost: Bool
  }

  /// The number of the window the events for `target` name, when another process serves the content:
  /// the process has a window of its own with the hosting window's bounds (an open or save panel's
  /// content is drawn in one), and that is the one its AppKit finds; the hosting window's number stays
  /// when there is none. Not read from Codex, measured on 2026-12-05 on a save panel: sent to the
  /// panel's process with the hosting window's number, a click on Cancel did nothing; with the
  /// process's own window of the same bounds it ended the panel.
  static func window(for target: Target, hostedIn hosting: CGRect, owned: [(id: UInt32, frame: CGRect)]) -> UInt32 {
    let candidates = owned.filter { $0.id != target.window && $0.frame.width > 0 && $0.frame.height > 0 }
    if let exact = candidates.first(where: {
      abs($0.frame.minX - hosting.minX) <= 2 && abs($0.frame.minY - hosting.minY) <= 2
        && abs($0.frame.width - hosting.width) <= 2 && abs($0.frame.height - hosting.height) <= 2
    }) {
      return exact.id
    }
    let hostingArea = hosting.width * hosting.height
    if hostingArea > 0 {
      var best: (id: UInt32, area: CGFloat)?
      for candidate in candidates {
        let overlap = candidate.frame.intersection(hosting)
        guard !overlap.isNull, !overlap.isEmpty else { continue }
        let overlapArea = overlap.width * overlap.height
        let candidateArea = candidate.frame.width * candidate.frame.height
        if overlapArea >= candidateArea * 0.8 && overlapArea >= hostingArea * 0.5 {
          if best == nil || overlapArea > best!.area { best = (candidate.id, overlapArea) }
        }
      }
      if let best { return best.id }
    }
    return target.window
  }

  enum Miss: Error, Equatable {
    /// No window of the app that is on screen lies at the point.
    case outside
    /// Another window is drawn over the point, or the window is not on screen: a click there would not
    /// reach what the app shows.
    case covered
    /// The window is in front there, but the whole screen has no element at the point.
    case nothing
  }

  /// The process and window the events of an action at the point name, or why there is none.
  ///
  /// Matches Codex's `ApplicationUIElement.target(forMouseEventAt:)`:
  /// - When the app's own window contains an AX element at the point (`facts.element == true`):
  ///   - If served by an out-of-process helper (`facts.served != nil`), target that helper without
  ///     requiring the window to be frontmost.
  ///   - If served in-process (`facts.served == nil`), target `(facts.app, window.window)` directly
  ///     WITHOUT setting `mustReach = true`, so occluded background windows can be clicked/scrolled/dragged
  ///     in the background without throwing `pointCovered`.
  /// - Only when `facts.served == nil && facts.element == false` (no AX element found at that coordinate
  ///   and not Safari) do we set `mustReach = true` and require `facts.frontmost` + `facts.wideElement`.
  static func target(_ facts: Facts) throws -> Target {
    guard let window = facts.window else { throw Miss.outside }
    var chosen: Target?
    var mustReach = false
    if window.pid == facts.app {
      if let served = facts.served {
        chosen = served
      } else if facts.element || facts.safari {
        chosen = Target(pid: facts.app, window: window.window)
      } else {
        mustReach = true
      }
    } else {
      chosen = window
    }
    if facts.frontmost, facts.wideElement {
      return facts.wideServed ?? Target(pid: facts.app, window: window.window)
    }
    if mustReach { throw facts.frontmost ? Miss.nothing : Miss.covered }
    return chosen ?? Target(pid: facts.app, window: window.window)
  }
}
