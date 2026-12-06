import AppKit
import ScreenCaptureKit

/// Per-window screenshots through ScreenCaptureKit, which captures a window
/// even when another window covers it.
@MainActor
enum Capture {
  static func preflight() -> Bool { CGPreflightScreenCaptureAccess() }

  /// Asks macOS to show the Screen Recording prompt once; returns true when access is already granted.
  static func request() -> Bool { CGRequestScreenCaptureAccess() }

  private static func isPermissionDenied(_ error: Error) -> Bool {
    let ns = error as NSError
    return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userDeclined.rawValue
  }

  static func captureWindow(
    pid: pid_t, windowId: UInt32, bounds: CGRect, limits: LimitsConfig, directory: URL,
    additionalWindows: [(id: Int, frame: Rect)] = []
  ) async throws -> ScreenshotRecord {
    guard bounds.width >= 1, bounds.height >= 1, bounds.width <= 100_000, bounds.height <= 100_000 else {
      throw FreeSkyError("windowUnavailable", "The window has no usable size, so it cannot be captured.")
    }
    let content: SCShareableContent
    do {
      content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    } catch {
      if isPermissionDenied(error) {
        throw Remediation.denied(Permission.screenRecording, launcher: Callers.launcher()?.name)
      }
      throw FreeSkyError("captureFailed", "Screen Recording is unavailable: \(error.localizedDescription). Run `freesky doctor` to check the permission.")
    }
    guard let window = content.windows.first(where: { $0.windowID == windowId && $0.owningApplication?.processID == pid }) else {
      throw FreeSkyError("windowUnavailable", "The window disappeared before it could be captured; call get_app_state again.")
    }
    let longest = max(bounds.width, bounds.height)
    let scale = min(max(limits.screenshotScale, 0.1), Double(max(1, limits.screenshotMaxEdge)) / longest)
    let configuration = SCStreamConfiguration()
    configuration.width = max(1, Int((bounds.width * scale).rounded()))
    configuration.height = max(1, Int((bounds.height * scale).rounded()))
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    configuration.ignoreGlobalClipSingleWindow = true
    configuration.scalesToFit = true
    let primaryImage: CGImage
    do {
      primaryImage = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
    } catch {
      if isPermissionDenied(error) {
        throw Remediation.denied(Permission.screenRecording, launcher: Callers.launcher()?.name)
      }
      throw FreeSkyError("captureFailed", "The window could not be captured: \(error.localizedDescription)")
    }

    var finalImage = primaryImage
    if !additionalWindows.isEmpty {
      let primaryWidth = primaryImage.width
      let primaryHeight = primaryImage.height
      let scaleX = Double(primaryWidth) / bounds.width
      let scaleY = Double(primaryHeight) / bounds.height
      var overlays: [(image: CGImage, rect: CGRect)] = []
      for extra in additionalWindows {
        guard extra.frame.width >= 1, extra.frame.height >= 1,
              let extraId = UInt32(exactly: extra.id),
              let extraWindow = content.windows.first(where: { $0.windowID == extraId && $0.owningApplication?.processID == pid })
        else { continue }
        let extraConfig = SCStreamConfiguration()
        extraConfig.width = max(1, Int((extra.frame.width * scaleX).rounded()))
        extraConfig.height = max(1, Int((extra.frame.height * scaleY).rounded()))
        extraConfig.showsCursor = false
        extraConfig.ignoreShadowsSingleWindow = true
        extraConfig.ignoreGlobalClipSingleWindow = true
        extraConfig.scalesToFit = true
        guard let extraImage = try? await SCScreenshotManager.captureImage(
          contentFilter: SCContentFilter(desktopIndependentWindow: extraWindow),
          configuration: extraConfig
        ) else { continue }
        let pxX = (extra.frame.x - bounds.origin.x) * scaleX
        let pxYTopDown = (extra.frame.y - bounds.origin.y) * scaleY
        let pxW = extra.frame.width * scaleX
        let pxH = extra.frame.height * scaleY
        // CGContext origin is bottom-left; flip top-down Y into bottom-up pixel space.
        let cgY = Double(primaryHeight) - pxYTopDown - pxH
        overlays.append((extraImage, CGRect(x: pxX, y: cgY, width: pxW, height: pxH)))
      }
      if !overlays.isEmpty {
        let colorSpace = (primaryImage.colorSpace?.model == .rgb ? primaryImage.colorSpace : nil)
          ?? CGColorSpace(name: CGColorSpace.sRGB)
          ?? CGColorSpaceCreateDeviceRGB()
        if let context = CGContext(
          data: nil,
          width: primaryWidth,
          height: primaryHeight,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
          context.interpolationQuality = .high
          context.draw(primaryImage, in: CGRect(x: 0, y: 0, width: primaryWidth, height: primaryHeight))
          for overlay in overlays {
            context.draw(overlay.image, in: overlay.rect)
          }
          if let composited = context.makeImage() {
            finalImage = composited
          }
        }
      }
    }

    guard let png = NSBitmapImageRep(cgImage: finalImage).representation(using: .png, properties: [:]) else {
      throw FreeSkyError("captureFailed", "The window screenshot could not be encoded as PNG.")
    }
    let stamp = Int(Date().timeIntervalSince1970 * 1000)
    let file = directory.appendingPathComponent("\(stamp)-\(UUID().uuidString.prefix(8)).png")
    try Paths.writePrivate(png, to: file)
    prune(directory)
    return ScreenshotRecord(
      path: file.path, url: file.absoluteString, width: finalImage.width, height: finalImage.height,
      pointsPerPixel: bounds.width / Double(max(1, finalImage.width)),
      pointsPerPixelY: bounds.height / Double(max(1, finalImage.height))
    )
  }

  /// Keeps the disk bounded: the newest 60 screenshots stay, older ones go.
  private static func prune(_ directory: URL) {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey]
    guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
    let dated = files.compactMap { file -> (URL, Date)? in
      guard file.pathExtension == "png",
        let date = try? file.resourceValues(forKeys: keys).contentModificationDate
      else { return nil }
      return (file, date)
    }.sorted { $0.1 > $1.1 }
    for (file, _) in dated.dropFirst(60) {
      try? FileManager.default.removeItem(at: file)
    }
  }
}
