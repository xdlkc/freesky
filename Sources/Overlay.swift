import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Click-through, screenshot-excluded target-window cursor indicator rendered while FreeSky
/// performs pointer/keyboard actions on a visible target window.
///
/// Mirrors Codex Computer Use's `ComputerUseCursor.Window` z-order behavior:
/// - Never creates or shows a floating window border or banner over the user's active apps.
/// - Places the subtle fog cursor at the target window's own window level (normally `.normal` / `0`)
///   and orders it immediately `.above` ONLY `targetWindowId`, so occluded background windows
///   never bleed through foreground apps.
/// - CRITICAL: Never touches `NSApplication.shared` or any AppKit window API unless `NSApp != nil`,
///   so headless CLI / `freesky mcp` invocations never register with LaunchServices.
@MainActor
final class ControlOverlay {
  static let shared = ControlOverlay()

  private var cursorPanel: OverlayPanel?
  private var cursorView: CursorActionView?
  private var cursorHideWorkItem: DispatchWorkItem?
  private var autoHideWorkItem: DispatchWorkItem?
  private var cursorGeneration: UInt64 = 0

  private init() {}

  // MARK: - Coordinate Conversion

  private static func primaryScreenHeight() -> CGFloat {
    if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first {
      return primary.frame.height
    }
    return CGDisplayBounds(CGMainDisplayID()).height
  }

  /// Converts a CoreGraphics top-down rect (origin at primary screen top-left)
  /// to an AppKit bottom-up rect (origin at primary screen bottom-left).
  static func appKitRect(from cgRect: Rect) -> NSRect {
    let primaryHeight = primaryScreenHeight()
    let originY = primaryHeight - CGFloat(cgRect.y + cgRect.height)
    return NSRect(x: CGFloat(cgRect.x), y: originY, width: CGFloat(cgRect.width), height: CGFloat(cgRect.height))
  }

  /// Converts a CoreGraphics top-down point to an AppKit bottom-up point.
  static func appKitPoint(from cgPoint: CGPoint) -> NSPoint {
    let primaryHeight = primaryScreenHeight()
    return NSPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
  }

  // MARK: - Public API

  /// Intentionally a no-op kept only for source compatibility.
  /// FreeSky follows Codex Computer Use's non-intrusive visual UX and never draws
  /// a floating window border or status pill over target or foreground windows.
  @available(*, deprecated, message: "Window border overlay has been removed; use showCursorAction(at:kind:targetWindowId:targetWindowLayer:) instead.")
  func showWindowBorder(frame: Rect, appName: String) {
    _ = frame
    _ = appName
  }

  /// Displays a subtle Codex-inspired soft glowing fog cursor centered at `point`, ordered
  /// immediately above `targetWindowId` at `targetWindowLayer`, and fades out smoothly over ~0.45s.
  ///
  /// Returns early without showing anything when `NSApp == nil`, `targetWindowId == nil`,
  /// or the target window is not on the active Space.
  func showCursorAction(
    at point: CGPoint,
    kind: String,
    targetWindowId: UInt32? = nil,
    targetWindowLayer: Int = 0
  ) {
    guard NSApp != nil else { return }
    guard point.x.isFinite, point.y.isFinite else { return }
    guard let wid = targetWindowId, wid != 0 else { return }

    guard Apps.isWindowOnActiveSpace(wid) else {
      hide()
      return
    }

    cursorGeneration &+= 1
    let gen = cursorGeneration
    cursorHideWorkItem?.cancel()
    cursorHideWorkItem = nil
    autoHideWorkItem?.cancel()
    autoHideWorkItem = nil

    let size: CGFloat = 56
    let center = Self.appKitPoint(from: point)
    let rect = NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)

    let panel: OverlayPanel
    let view: CursorActionView
    if let existingPanel = cursorPanel, let existingView = cursorView {
      panel = existingPanel
      view = existingView
    } else {
      panel = makeCursorPanel(frame: rect, level: targetWindowLayer)
      view = CursorActionView(frame: NSRect(origin: .zero, size: rect.size))
      view.autoresizingMask = [.width, .height]
      panel.contentView = view
      cursorPanel = panel
      cursorView = view
    }

    panel.level = NSWindow.Level(rawValue: targetWindowLayer)
    panel.collectionBehavior = [.ignoresCycle, .transient]
    panel.ignoresMouseEvents = true
    panel.sharingType = .none
    panel.setFrame(rect, display: false)
    view.frame = NSRect(origin: .zero, size: rect.size)

    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      panel.animator().alphaValue = 1.0
    }
    panel.alphaValue = 1.0
    panel.order(.above, relativeTo: Int(wid))
    view.trigger(kind: kind)

    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.45
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 0.0
    }

    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.cursorGeneration == gen else { return }
        self.cursorPanel?.orderOut(nil)
      }
    }
    cursorHideWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.48, execute: work)
  }

  /// Schedules hiding the cursor overlay after `seconds` if it is still visible.
  /// Does not delay an in-progress `showCursorAction` fade-out.
  func scheduleAutoHide(after seconds: TimeInterval = 1.5) {
    guard NSApp != nil else { return }
    autoHideWorkItem?.cancel()
    let gen = cursorGeneration
    let delay = max(0.05, seconds)
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.cursorGeneration == gen else { return }
        guard let panel = self.cursorPanel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
          context.duration = 0.16
          context.timingFunction = CAMediaTimingFunction(name: .easeOut)
          panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
          Task { @MainActor in
            guard let self, self.cursorGeneration == gen else { return }
            self.cursorPanel?.orderOut(nil)
          }
        })
      }
    }
    autoHideWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Cancels any scheduled hide timers and immediately hides the cursor overlay window.
  func hide() {
    cursorGeneration &+= 1
    cursorHideWorkItem?.cancel()
    cursorHideWorkItem = nil
    autoHideWorkItem?.cancel()
    autoHideWorkItem = nil
    cursorPanel?.orderOut(nil)
  }

  // MARK: - Panel Construction

  private func makeCursorPanel(frame: NSRect, level: Int) -> OverlayPanel {
    let panel = OverlayPanel(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.sharingType = .none
    panel.level = NSWindow.Level(rawValue: level)
    panel.collectionBehavior = [.ignoresCycle, .transient]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.animationBehavior = .none
    return panel
  }
}

// MARK: - Non-activating Click-Through Panel

private final class OverlayPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

// MARK: - Soft Fog Cursor View

private final class CursorActionView: NSView {
  private let fogLayer = CAGradientLayer()
  private let coreLayer = CAShapeLayer()

  override var isOpaque: Bool { false }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    setupLayers()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    setupLayers()
  }

  private func setupLayers() {
    guard let root = layer else { return }

    fogLayer.type = .radial
    fogLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
    fogLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
    fogLayer.locations = [0.0, 0.42, 0.76, 1.0]
    root.addSublayer(fogLayer)

    coreLayer.lineWidth = 1.0
    coreLayer.shadowOffset = .zero
    coreLayer.shadowRadius = 4.5
    coreLayer.shadowOpacity = 0.65
    root.addSublayer(coreLayer)
  }

  func trigger(kind: String) {
    let accent: NSColor
    switch kind.lowercased() {
    case "drag":
      accent = NSColor(calibratedRed: 0.54, green: 0.44, blue: 0.98, alpha: 1.0)
    case "scroll":
      accent = NSColor(calibratedRed: 0.24, green: 0.78, blue: 0.68, alpha: 1.0)
    case "type", "paste", "key", "press":
      accent = NSColor(calibratedRed: 0.96, green: 0.68, blue: 0.30, alpha: 1.0)
    default:
      accent = NSColor(calibratedRed: 0.32, green: 0.72, blue: 0.98, alpha: 1.0)
    }

    let center = CGPoint(x: bounds.midX, y: bounds.midY)
    let dotDiameter: CGFloat = 8.0
    let dotRect = NSRect(
      x: center.x - dotDiameter / 2,
      y: center.y - dotDiameter / 2,
      width: dotDiameter,
      height: dotDiameter
    )

    CATransaction.begin()
    CATransaction.setDisableActions(true)

    fogLayer.removeAllAnimations()
    coreLayer.removeAllAnimations()

    fogLayer.bounds = bounds
    fogLayer.position = center
    fogLayer.colors = [
      accent.withAlphaComponent(0.36).cgColor,
      accent.withAlphaComponent(0.14).cgColor,
      accent.withAlphaComponent(0.03).cgColor,
      accent.withAlphaComponent(0.0).cgColor,
    ]
    fogLayer.opacity = 1.0

    coreLayer.bounds = bounds
    coreLayer.position = center
    coreLayer.path = CGPath(ellipseIn: dotRect, transform: nil)
    coreLayer.fillColor = NSColor.white.withAlphaComponent(0.92).cgColor
    coreLayer.strokeColor = accent.withAlphaComponent(0.55).cgColor
    coreLayer.shadowColor = accent.cgColor
    coreLayer.opacity = 1.0

    CATransaction.commit()

    let timing = CAMediaTimingFunction(name: .easeOut)

    let fogScale = CABasicAnimation(keyPath: "transform.scale")
    fogScale.fromValue = 0.72
    fogScale.toValue = 1.12
    fogScale.duration = 0.44
    fogScale.timingFunction = timing
    fogScale.fillMode = .forwards
    fogScale.isRemovedOnCompletion = false

    let fogOpacity = CABasicAnimation(keyPath: "opacity")
    fogOpacity.fromValue = 1.0
    fogOpacity.toValue = 0.0
    fogOpacity.duration = 0.44
    fogOpacity.timingFunction = timing
    fogOpacity.fillMode = .forwards
    fogOpacity.isRemovedOnCompletion = false

    let coreScale = CABasicAnimation(keyPath: "transform.scale")
    coreScale.fromValue = 1.0
    coreScale.toValue = 0.76
    coreScale.duration = 0.42
    coreScale.timingFunction = timing
    coreScale.fillMode = .forwards
    coreScale.isRemovedOnCompletion = false

    fogLayer.add(fogScale, forKey: "freesky.fog.scale")
    fogLayer.add(fogOpacity, forKey: "freesky.fog.opacity")
    coreLayer.add(coreScale, forKey: "freesky.core.scale")
  }
}
