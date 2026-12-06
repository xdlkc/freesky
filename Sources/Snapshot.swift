import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// One rendered line of a snapshot: the number agents use and where it was.
struct SnapshotElement: Codable {
  var index: Int
  var path: [Int]
  var role: String
  var identifier: String?
  var title: String?
  var description: String?
  var help: String?
  var frame: Rect?
  var actions: [String]

  init(
    index: Int, path: [Int], role: String, identifier: String?, title: String?,
    description: String? = nil, help: String?, frame: Rect?, actions: [String]
  ) {
    self.index = index
    self.path = path
    self.role = role
    self.identifier = identifier
    self.title = title
    self.description = description
    self.help = help
    self.frame = frame
    self.actions = actions
  }

  var signature: String {
    Ax.signature(role: role, identifier: identifier, title: title, description: description, help: help)
  }
}

struct ScreenshotRecord: Codable {
  var path: String
  var url: String
  var width: Int
  var height: Int
  var pointsPerPixel: Double
  var pointsPerPixelY: Double? = nil

  var json: [String: Any] {
    var result: [String: Any] = [
      "path": path, "url": url, "width": width, "height": height, "points_per_pixel": pointsPerPixel,
    ]
    if let pointsPerPixelY { result["points_per_pixel_y"] = pointsPerPixelY }
    return result
  }
}

/// The result of one observation. Actions look up the element they were given
/// here, then check the live app still has it.
struct Snapshot: Codable {
  var version = 1
  var app: String
  var bundleIdentifier: String?
  var pid: Int32
  var windowId: UInt32
  var windowFrame: Rect
  var screenshot: ScreenshotRecord?
  var createdAt = Date()
  var elements: [SnapshotElement] = []
  var renderedLines: [String]? = nil

  /// Screenshot pixels are relative to the window's top-left corner.
  func screenPoint(x: Double, y: Double) -> CGPoint {
    screenPoint(x: x, y: y, windowFrame: windowFrame.cgRect)
  }

  func screenPoint(x: Double, y: Double, windowFrame frame: Rect?) -> CGPoint {
    screenPoint(x: x, y: y, windowFrame: frame?.cgRect ?? self.windowFrame.cgRect)
  }

  func screenPoint(x: Double, y: Double, windowFrame frame: CGRect?) -> CGPoint {
    let target = frame ?? windowFrame.cgRect
    let scaleX = screenshot?.pointsPerPixel ?? 1
    let scaleY = screenshot?.pointsPerPixelY ?? scaleX
    return CGPoint(x: target.origin.x + x * scaleX, y: target.origin.y + y * scaleY)
  }

  /// The part of an element that shows: inside each scroll area it is in, and inside the window. A
  /// log or a web page is taller than both, so its own centre is somewhere the pointer cannot reach
  /// what is seen of it. Nil when the element is scrolled out of its scroll area: then nothing of it
  /// shows. What lies outside the window frame is returned as it is, not dropped: a popover's
  /// content is listed under the window it belongs to.
  func shownPart(of element: AxNode) -> CGRect? {
    shownPart(of: element, windowFrame: windowFrame.cgRect)
  }

  func shownPart(of element: AxNode, windowFrame frame: Rect?) -> CGRect? {
    shownPart(of: element, windowFrame: frame?.cgRect ?? self.windowFrame.cgRect)
  }

  func shownPart(of element: AxNode, windowFrame frame: CGRect?) -> CGRect? {
    guard var shown = element.frame else { return nil }
    let activeWindow = frame ?? windowFrame.cgRect
    let dx = activeWindow.origin.x - windowFrame.x
    let dy = activeWindow.origin.y - windowFrame.y
    for area in elements
    where area.role == "scrollarea" && element.path.count > area.path.count && element.path.starts(with: area.path) {
      guard let areaFrame = area.frame else { continue }
      shown = shown.intersection(areaFrame.cgRect.offsetBy(dx: dx, dy: dy))
      if shown.isNull || shown.isEmpty { return nil }
    }
    // Open menus/popovers/sheets (negative-prefixed paths) routinely extend beyond the parent window bounds.
    if let first = element.path.first, first < 0 {
      return shown
    }
    let inWindow = shown.intersection(activeWindow)
    return inWindow.isNull || inWindow.isEmpty ? shown : inWindow
  }
}

struct SnapshotStore {
  let directory: URL

  static func key(bundleIdentifier: String?, pid: Int32) -> String {
    let source = bundleIdentifier ?? "pid-\(pid)"
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
    let cleaned = source.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
    return String(("snapshot-" + String(cleaned)).prefix(160))
  }

  static func key(bundleIdentifier: String?, pid: Int32, windowId: UInt32) -> String {
    "\(key(bundleIdentifier: bundleIdentifier, pid: pid))-w\(windowId)"
  }

  func url(_ key: String) -> URL { directory.appendingPathComponent("\(key).json") }

  func save(_ snapshot: Snapshot, key: String) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(snapshot)
    try Paths.writePrivate(data, to: url(key))
    let windowSuffix = "-w\(snapshot.windowId)"
    if !key.hasSuffix(windowSuffix) {
      try? Paths.writePrivate(data, to: url(key + windowSuffix))
    }
    prune()
  }

  func load(_ key: String) -> Snapshot? {
    guard let data = try? Data(contentsOf: url(key)) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(Snapshot.self, from: data)
  }

  func load(_ key: String, windowId: UInt32) -> Snapshot? {
    if let specific = load("\(key)-w\(windowId)") { return specific }
    if let fallback = load(key), fallback.windowId == windowId { return fallback }
    return nil
  }

  func load(bundleId: String?, pid: Int32 = 0, windowId: Int? = nil) -> Snapshot? {
    let base = SnapshotStore.key(bundleIdentifier: bundleId, pid: pid)
    if let windowId, let id = UInt32(exactly: windowId) { return load(base, windowId: id) }
    return load(base)
  }

  func load(bundleId: String?, pid: Int32 = 0, windowId: UInt32) -> Snapshot? {
    load(SnapshotStore.key(bundleIdentifier: bundleId, pid: pid), windowId: windowId)
  }

  /// Keeps the snapshot cache bounded: the newest 100 files stay, older ones go.
  private func prune(keep: Int = 100) {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey]
    guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
    let dated = files.compactMap { file -> (URL, Date)? in
      guard file.pathExtension == "json",
            let date = try? file.resourceValues(forKeys: keys).contentModificationDate
      else { return nil }
      return (file, date)
    }.sorted { $0.1 > $1.1 }
    for (file, _) in dated.dropFirst(keep) {
      try? FileManager.default.removeItem(at: file)
    }
  }
}

enum Resolver {
  static func element(at path: [Int], from root: AXUIElement) -> AXUIElement? {
    var element = root
    for index in path {
      guard let child = Ax.child(element, index: index) else { return nil }
      element = child
    }
    return element
  }

  /// Searches a list of `(rootElement, initialPath)` trees by bounded DFS for a unique element
  /// matching `record.signature`.
  private static func findUniqueBySignature(
    _ record: SnapshotElement,
    roots: [(AXUIElement, [Int])],
    limits: LimitsConfig,
    deadline: Date
  ) -> (element: AXUIElement, node: AxNode)? {
    var matches: [(AXUIElement, AxNode)] = []
    var pending = roots
    var complete = true
    var budget = max(1, limits.maxNodes)
    while let (element, path) = pending.popLast(), budget > 0 {
      if Date() >= deadline {
        complete = false
        break
      }
      budget -= 1
      let node = Ax.describe(element, path: path)
      if Ax.signature(node) == record.signature {
        matches.append((element, node))
        if matches.count > 1 {
          complete = false
          break
        }
      }
      let depth = path.first.map({ $0 < 0 }) == true ? max(0, path.count - 1) : path.count
      if depth >= limits.maxDepth {
        if (Ax.childCount(element) ?? 0) > 0 { complete = false }
        continue
      }
      let read = Ax.children(element, offset: 0, limit: limits.maxChildren)
      if let children = read.fetched {
        if children.count == limits.maxChildren, (Ax.childCount(element) ?? limits.maxChildren) > limits.maxChildren {
          complete = false
        }
        for (offset, child) in children.enumerated() { pending.append((child, path + [offset])) }
      } else if Ax.childrenMissing(read.error, of: element) {
        complete = false  // a subtree the app did not give was not searched
      }
    }
    if complete, pending.isEmpty, matches.count == 1, var only = matches.first {
      only.1.actions = Ax.actions(only.0)
      return only
    }
    return nil
  }

  static func resolve(
    index: Int, snapshot: Snapshot, root: AXUIElement, limits: LimitsConfig, timeout: TimeInterval = Ax.defaultWalkTimeout
  ) throws -> (element: AXUIElement, node: AxNode, record: SnapshotElement) {
    guard let record = snapshot.elements.first(where: { $0.index == index }) else {
      throw stale(index, "Unknown element ID \(index) for this window; call get_app_state again and use indices from the new tree.")
    }

    let deadline = Date().addingTimeInterval(max(0.5, timeout))
    let isExtraPath = record.path.first.map({ $0 < 0 }) == true

    // Fast path for extra menu/popover/sheet elements (path starts with `-1 - extraIndex`).
    if isExtraPath {
      let extraIndex = -(record.path[0] + 1)
      let subPath = Array(record.path.dropFirst())
      let extraRoots = Ax.openMenuAndPopoverElements(of: Ax.application(snapshot.pid), window: root)
      if extraIndex >= 0, extraIndex < extraRoots.count,
         let el = element(at: subPath, from: extraRoots[extraIndex])
      {
        var node = Ax.describe(el, path: record.path)
        if Ax.signature(node) == record.signature {
          node.actions = Ax.actions(el)
          return (el, node, record)
        }
      }
      if !extraRoots.isEmpty {
        let searchRoots = extraRoots.enumerated().map { ($0.element, [-1 - $0.offset]) }
        var extraLimits = limits
        extraLimits.maxNodes = min(limits.maxNodes, 800)
        extraLimits.maxDepth = min(limits.maxDepth, 16)
        if let found = findUniqueBySignature(record, roots: searchRoots, limits: extraLimits, deadline: deadline) {
          return (found.element, found.node, record)
        }
      }
    } else if let element = element(at: record.path, from: root) {
      var node = Ax.describe(element, path: record.path)
      if Ax.signature(node) == record.signature {
        node.actions = Ax.actions(element)
        return (element, node, record)
      }
    }

    // The tree moved. Accept exactly one element that still has the same role, identifier, title, description and help.
    // Uniqueness is only proven by a complete search, so any budget/depth/time/truncation cutoff ends in "refresh".
    if let found = findUniqueBySignature(record, roots: [(root, [])], limits: limits, deadline: deadline) {
      return (found.element, found.node, record)
    }

    // If a non-extra element moved into an open menu/sheet/popover, check extras as a final fallback.
    if !isExtraPath, Date() < deadline {
      let extraRoots = Ax.openMenuAndPopoverElements(of: Ax.application(snapshot.pid), window: root)
      if !extraRoots.isEmpty {
        let searchRoots = extraRoots.enumerated().map { ($0.element, [-1 - $0.offset]) }
        var extraLimits = limits
        extraLimits.maxNodes = min(limits.maxNodes, 800)
        extraLimits.maxDepth = min(limits.maxDepth, 16)
        if let found = findUniqueBySignature(record, roots: searchRoots, limits: extraLimits, deadline: deadline) {
          return (found.element, found.node, record)
        }
      }
    }

    throw stale(index, "Element \(index) is no longer in this window (role \(record.role), title \(record.title ?? record.description ?? "-")); call get_app_state again.")
  }

  private static func stale(_ index: Int, _ message: String) -> FreeSkyError {
    FreeSkyError("staleElementIndex", message, details: ["index": index])
  }
}
