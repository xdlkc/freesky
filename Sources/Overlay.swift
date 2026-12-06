import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Click-through, screenshot-excluded visual overlay rendered while FreeSky controls a target app.
///
/// CRITICAL: Never touches `NSApplication.shared` or any AppKit window API unless `NSApp != nil`,
/// so headless CLI / `freesky mcp` invocations never register with LaunchServices.
@MainActor
final class ControlOverlay {
  static let shared = ControlOverlay()

  private var borderPanel: OverlayPanel?
  private var borderView: WindowBorderView?
  private var cursorPanel: OverlayPanel?
  private var cursorView: CursorActionView?
  private var hideWorkItem: DispatchWorkItem?
  private var cursorHideWorkItem: DispatchWorkItem?
  private var borderGeneration: UInt64 = 0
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

  /// Displays a translucent cyan/blue rounded border around `frame` and a top-right status pill.
  func showWindowBorder(frame: Rect, appName: String) {
    guard NSApp != nil else { return }
    guard frame.width.isFinite, frame.height.isFinite, frame.x.isFinite, frame.y.isFinite else { return }
    guard frame.width >= 4, frame.height >= 4 else { return }

    borderGeneration &+= 1
    hideWorkItem?.cancel()
    hideWorkItem = nil

    let pad: CGFloat = 4
    let targetRect = Self.appKitRect(from: frame).insetBy(dx: -pad, dy: -pad)

    let panel: OverlayPanel
    let view: WindowBorderView
    let wasVisible: Bool
    if let existingPanel = borderPanel, let existingView = borderView {
      panel = existingPanel
      view = existingView
      wasVisible = panel.isVisible && panel.alphaValue > 0.05
    } else {
      panel = makeOverlayPanel(frame: targetRect)
      view = WindowBorderView(frame: NSRect(origin: .zero, size: targetRect.size))
      view.autoresizingMask = [.width, .height]
      panel.contentView = view
      borderPanel = panel
      borderView = view
      wasVisible = false
    }

    panel.setFrame(targetRect, display: false)
    view.frame = NSRect(origin: .zero, size: targetRect.size)
    view.borderInset = pad
    view.labelText = "FreeSky · \(appName) · Esc 中断"
    view.needsDisplay = true

    if !wasVisible {
      panel.alphaValue = 0
    }
    panel.orderFrontRegardless()

    NSAnimationContext.runAnimationGroup { context in
      context.duration = wasVisible ? 0.08 : 0.14
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 1.0
    }

    scheduleAutoHide(after: 2.0)
  }

  /// Displays a compact animated ripple/badge centered at `point` and fades out smoothly over ~0.45s.
  func showCursorAction(at point: CGPoint, kind: String) {
    guard NSApp != nil else { return }
    guard point.x.isFinite, point.y.isFinite else { return }

    cursorGeneration &+= 1
    let gen = cursorGeneration
    cursorHideWorkItem?.cancel()
    cursorHideWorkItem = nil

    let size: CGFloat = 44
    let center = Self.appKitPoint(from: point)
    let rect = NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)

    let panel: OverlayPanel
    let view: CursorActionView
    if let existingPanel = cursorPanel, let existingView = cursorView {
      panel = existingPanel
      view = existingView
    } else {
      panel = makeOverlayPanel(frame: rect)
      view = CursorActionView(frame: NSRect(origin: .zero, size: rect.size))
      view.autoresizingMask = [.width, .height]
      panel.contentView = view
      cursorPanel = panel
      cursorView = view
    }

    panel.setFrame(rect, display: false)
    view.frame = NSRect(origin: .zero, size: rect.size)
    panel.alphaValue = 1.0
    panel.orderFrontRegardless()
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

  /// Schedules hiding the window border overlay after `seconds`.
  func scheduleAutoHide(after seconds: TimeInterval = 1.5) {
    guard NSApp != nil else { return }
    hideWorkItem?.cancel()
    let gen = borderGeneration
    let delay = max(0.05, seconds)
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.borderGeneration == gen else { return }
        guard let panel = self.borderPanel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
          context.duration = 0.18
          context.timingFunction = CAMediaTimingFunction(name: .easeIn)
          panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
          Task { @MainActor in
            guard let self, self.borderGeneration == gen else { return }
            self.borderPanel?.orderOut(nil)
          }
        })
      }
    }
    hideWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Cancels any scheduled hide timers and immediately hides all overlay windows.
  func hide() {
    borderGeneration &+= 1
    cursorGeneration &+= 1
    hideWorkItem?.cancel()
    hideWorkItem = nil
    cursorHideWorkItem?.cancel()
    cursorHideWorkItem = nil
    borderPanel?.orderOut(nil)
    cursorPanel?.orderOut(nil)
  }

  // MARK: - Panel Construction

  private func makeOverlayPanel(frame: NSRect) -> OverlayPanel {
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
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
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

// MARK: - Window Border View

private final class WindowBorderView: NSView {
  var borderInset: CGFloat = 4
  var labelText: String = "FreeSky · Esc 中断"

  override var isOpaque: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.clear.setFill()
    dirtyRect.fill()

    let lineWidth: CGFloat = 2.5
    let strokeRect = bounds.insetBy(dx: borderInset, dy: borderInset)
    guard strokeRect.width > 4, strokeRect.height > 4 else { return }

    let radius: CGFloat = min(10, min(strokeRect.width, strokeRect.height) / 4)

    // Subtle outer glow
    let outerPath = NSBezierPath(roundedRect: strokeRect.insetBy(dx: -1.25, dy: -1.25), xRadius: radius + 1, yRadius: radius + 1)
    NSColor(calibratedRed: 0.10, green: 0.65, blue: 1.0, alpha: 0.24).setStroke()
    outerPath.lineWidth = 5.0
    outerPath.stroke()

    // Crisp translucent cyan/blue border
    let borderPath = NSBezierPath(roundedRect: strokeRect, xRadius: radius, yRadius: radius)
    NSColor(calibratedRed: 0.16, green: 0.72, blue: 1.0, alpha: 0.90).setStroke()
    borderPath.lineWidth = lineWidth
    borderPath.stroke()

    // Top-right pill badge inside the border so it never clips off-screen on full-screen windows.
    let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: NSColor.white,
    ]
    let attributed = NSAttributedString(string: labelText, attributes: attributes)
    let textSize = attributed.size()
    let pillPadX: CGFloat = 9
    let pillPadY: CGFloat = 4
    let maxPillWidth = max(48, strokeRect.width - 16)
    let pillWidth = min(maxPillWidth, ceil(textSize.width) + pillPadX * 2)
    let pillHeight = ceil(textSize.height) + pillPadY * 2
    guard strokeRect.height >= pillHeight + 12 else { return }

    let pillRect = NSRect(
      x: strokeRect.maxX - pillWidth - 8,
      y: strokeRect.maxY - pillHeight - 8,
      width: pillWidth,
      height: pillHeight
    )

    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillHeight / 2, yRadius: pillHeight / 2)
    NSColor(calibratedRed: 0.05, green: 0.11, blue: 0.18, alpha: 0.84).setFill()
    pillPath.fill()

    NSColor(calibratedRed: 0.20, green: 0.76, blue: 1.0, alpha: 0.75).setStroke()
    pillPath.lineWidth = 1.0
    pillPath.stroke()

    let textRect = NSRect(
      x: pillRect.minX + pillPadX,
      y: pillRect.minY + (pillHeight - textSize.height) / 2,
      width: pillWidth - pillPadX * 2,
      height: textSize.height
    )
    attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
  }
}

// MARK: - Cursor Action Ripple View

private final class CursorActionView: NSView {
  private let ringLayer = CAShapeLayer()
  private let fillLayer = CAShapeLayer()
  private let badgeLayer = CATextLayer()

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

    fillLayer.lineWidth = 0
    root.addSublayer(fillLayer)

    ringLayer.fillColor = NSColor.clear.cgColor
    ringLayer.lineWidth = 2.5
    root.addSublayer(ringLayer)

    badgeLayer.alignmentMode = .center
    badgeLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    badgeLayer.font = NSFont.systemFont(ofSize: 9, weight: .bold)
    badgeLayer.fontSize = 9
    badgeLayer.foregroundColor = NSColor.white.cgColor
    root.addSublayer(badgeLayer)
  }

  func trigger(kind: String) {
    let normalized = kind.lowercased()
    let accent: NSColor
    let glyph: String
    switch normalized {
    case "drag":
      accent = NSColor(calibratedRed: 0.56, green: 0.36, blue: 1.0, alpha: 1.0)
      glyph = "⇄"
    case "scroll":
      accent = NSColor(calibratedRed: 0.12, green: 0.78, blue: 0.62, alpha: 1.0)
      glyph = "↕"
    case "type", "paste", "key", "press":
      accent = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.16, alpha: 1.0)
      glyph = "T"
    default:
      accent = NSColor(calibratedRed: 0.16, green: 0.72, blue: 1.0, alpha: 1.0)
      glyph = "•"
    }

    let center = CGPoint(x: bounds.midX, y: bounds.midY)
    let ringRect = bounds.insetBy(dx: 4, dy: 4)
    let dotRect = NSRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)

    CATransaction.begin()
    CATransaction.setDisableActions(true)

    ringLayer.removeAllAnimations()
    fillLayer.removeAllAnimations()

    ringLayer.bounds = bounds
    ringLayer.position = center
    ringLayer.path = CGPath(ellipseIn: ringRect, transform: nil)
    ringLayer.strokeColor = accent.withAlphaComponent(0.92).cgColor

    fillLayer.bounds = bounds
    fillLayer.position = center
    fillLayer.path = CGPath(ellipseIn: dotRect, transform: nil)
    fillLayer.fillColor = accent.withAlphaComponent(0.85).cgColor

    badgeLayer.string = glyph
    badgeLayer.frame = NSRect(x: center.x - 8, y: center.y - 6.5, width: 16, height: 13)
    CATransaction.commit()

    let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
    scaleAnim.fromValue = 0.45
    scaleAnim.toValue = 1.08
    scaleAnim.duration = 0.42
    scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
    scaleAnim.fillMode = .forwards
    scaleAnim.isRemovedOnCompletion = false

    let opacityAnim = CABasicAnimation(keyPath: "opacity")
    opacityAnim.fromValue = 0.95
    opacityAnim.toValue = 0.0
    opacityAnim.duration = 0.44
    opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
    opacityAnim.fillMode = .forwards
    opacityAnim.isRemovedOnCompletion = false

    ringLayer.add(scaleAnim, forKey: "freesky.ripple.scale")
    ringLayer.add(opacityAnim, forKey: "freesky.ripple.opacity")
  }
}
