import CoreGraphics
import Foundation

struct Rendered {
  var lines: [String] = []
  var elements: [SnapshotElement] = []
  var truncated = false
  var omitted = 0
  var characters = 0

  var text: String { lines.joined(separator: "\n") }
}

enum RoleKind {
  /// Structural nodes that carry no text are flattened into their children.
  static let containers: Set<String> = [
    "group", "generic", "filler", "unknown", "any", "section", "layoutarea", "layoutitem",
    "box", "view", "frame", "pane", "stack", "deck", "splitview",
  ]
  static let textLike: Set<String> = ["text", "label", "heading", "caption", "description"]
  /// Nodes whose own line says everything; their inner text is dropped.
  static let compact: Set<String> = [
    "button", "menuitem", "checkbox", "radio", "popup", "menubutton", "link", "tab",
    "image", "slider", "disclosuretriangle", "progressbar", "incrementor",
  ]
  static let interactable: Set<String> = [
    "button", "textfield", "textarea", "securetextfield", "checkbox", "radio", "popup", "menubutton",
    "menuitem", "link", "combobox", "slider", "tab", "tabgroup", "image", "incrementor",
    "disclosuretriangle", "row", "cell", "searchfield", "datepicker", "stepper", "rating",
    "colorwell", "scrollbar", "menubar", "toolbar", "splitter", "handle",
  ]
  /// Actions every control is expected to have; only the rest are worth a line.
  static let primaryActions: Set<String> = ["axpress", "axscrolltovisible", "axraise"]
}

/// Progressively compacts long `http://` / `https://` URLs so browser accessibility trees stay
/// within token budgets while keeping hosts and meaningful path context readable.
struct URLShortener {
  let perURLLimit: Int
  let totalBudget: Int
  private(set) var usedChars: Int = 0

  init(perURLLimit: Int = 120, totalBudget: Int = 1500) {
    self.perURLLimit = max(24, perURLLimit)
    self.totalBudget = max(self.perURLLimit, totalBudget)
  }

  /// Shortens any `http://` or `https://` URLs found inside `text`.
  mutating func shortenText(_ text: String) -> String {
    guard text.contains("http://") || text.contains("https://") else { return text }
    var output = ""
    output.reserveCapacity(text.count)
    var cursor = text.startIndex
    while cursor < text.endIndex {
      let remaining = text[cursor...]
      let httpRange = remaining.range(of: "http://")
      let httpsRange = remaining.range(of: "https://")
      let nextRange: Range<String.Index>?
      switch (httpRange, httpsRange) {
      case let (a?, b?): nextRange = a.lowerBound <= b.lowerBound ? a : b
      case let (a?, nil): nextRange = a
      case let (nil, b?): nextRange = b
      case (nil, nil): nextRange = nil
      }
      guard let startRange = nextRange else {
        output.append(contentsOf: remaining)
        break
      }
      output.append(contentsOf: text[cursor..<startRange.lowerBound])
      var end = startRange.lowerBound
      while end < text.endIndex {
        let ch = text[end]
        if ch.isWhitespace || ch == "\"" || ch == "'" || ch == "<" || ch == ">" { break }
        end = text.index(after: end)
      }
      // Trim trailing closing punctuation that belongs to surrounding prose, not the URL.
      var trimmedEnd = end
      while trimmedEnd > startRange.upperBound {
        let prev = text.index(before: trimmedEnd)
        let ch = text[prev]
        if ch == ")" || ch == "]" || ch == "," || ch == ";" || ch == "." {
          trimmedEnd = prev
        } else {
          break
        }
      }
      let rawURL = String(text[startRange.lowerBound..<trimmedEnd])
      output.append(shortenURL(rawURL))
      cursor = trimmedEnd
    }
    return output
  }

  /// Shortens a single URL according to `perURLLimit` and remaining `totalBudget`.
  mutating func shortenURL(_ raw: String) -> String {
    // The total budget is soft, but a short URL must not lose its query or fragment
    // merely because an earlier element consumed the budget.
    let effectiveLimit = min(perURLLimit, max(48, totalBudget - usedChars))
    let length = raw.count
    if length <= effectiveLimit {
      usedChars += length
      return raw
    }

    let compacted = compactURL(raw, limit: effectiveLimit)
    usedChars += compacted.count
    return compacted
  }

  private func compactURL(_ raw: String, limit: Int) -> String {
    if var components = URLComponents(string: raw) {
      // Stage 1: drop fragment (#...).
      if components.fragment != nil {
        components.fragment = nil
        if let candidate = components.string, candidate.count <= limit { return candidate }
      }
      // Stage 2: drop query parameters (?...).
      if components.query != nil || components.percentEncodedQuery != nil {
        components.query = nil
        components.percentEncodedQuery = nil
        if let candidate = components.string, candidate.count <= limit { return candidate }
      }
      // Stage 3: collapse middle path segments with literal `…` (avoiding URLComponents percent-encoding).
      let segments = components.path.split(separator: "/").map(String.init)
      components.path = ""
      let origin = components.string ?? ""
      if !origin.isEmpty {
        if segments.count >= 3 {
          let candidate = "\(origin)/\(segments.first!)/…/\(segments.last!)"
          if candidate.count <= limit { return candidate }
        }
        if segments.count >= 2 {
          let candidate = "\(origin)/…/\(segments.last!)"
          if candidate.count <= limit { return candidate }
        }
        if let last = segments.last {
          let base = "\(origin)/…"
          let room = limit - base.count - 1
          if room >= 12 {
            let headLen = room / 2
            let tailLen = room - headLen - 1
            let shortenedLast = String(last.prefix(headLen)) + "…" + String(last.suffix(max(1, tailLen)))
            let candidate = "\(base)/\(shortenedLast)"
            if candidate.count <= limit { return candidate }
          }
          if base.count <= limit { return base }
        }
        return hardTruncate(origin, limit: limit)
      }
      if let fallback = components.string {
        return hardTruncate(fallback, limit: limit)
      }
    }

    // Fallback for malformed URLs that URLComponents cannot parse.
    var text = raw
    if let hash = text.firstIndex(of: "#") {
      text = String(text[..<hash])
      if text.count <= limit { return text }
    }
    if let query = text.firstIndex(of: "?") {
      text = String(text[..<query])
      if text.count <= limit { return text }
    }
    return hardTruncate(text, limit: limit)
  }

  private func hardTruncate(_ text: String, limit: Int) -> String {
    guard text.count > limit else { return text }
    return String(text.prefix(max(1, limit - 1))) + "…"
  }
}

/// Turns an accessibility tree into the numbered text agents read. The rules
/// keep the text small: empty and structural nodes disappear, runs of labels
/// merge, and a control's own title replaces its inner labels.
enum TextRenderer {
  static let maxTextLength = 300

  static func escape(_ text: String) -> String {
    var output = text.replacingOccurrences(of: "\\", with: "\\\\")
    for (from, to) in [("\n", "\\n"), ("\r", "\\r"), ("\t", "\\t")] {
      output = output.replacingOccurrences(of: from, with: to)
    }
    if output.count > maxTextLength {
      output = String(output.prefix(maxTextLength)) + "…"
    }
    return output
  }

  /// Collapses embedded CR/LF newlines (such as SwiftUI custom action descriptors) into single spaces.
  static func sanitizeInline(_ text: String) -> String {
    guard text.contains(where: { $0.isNewline }) else {
      return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var output = ""
    output.reserveCapacity(text.count)
    var pendingSpace = false
    for ch in text {
      if ch.isNewline || ch == " " || ch == "\t" {
        if !output.isEmpty { pendingSpace = true }
      } else {
        if pendingSpace {
          output.append(" ")
          pendingSpace = false
        }
        output.append(ch)
      }
    }
    return output
  }

  static func secondaryActions(_ node: AxNode) -> [String] {
    node.actions.filter { !RoleKind.primaryActions.contains($0.lowercased()) }
  }

  static func hasText(_ node: AxNode) -> Bool {
    [node.title, node.description, node.value, node.help, node.identifier].contains { nonEmpty($0) != nil }
  }

  /// The name a line gives an element: its title, or else what it is described as.
  static func label(_ node: AxNode) -> String? { nonEmpty(node.title) ?? nonEmpty(node.description) }

  /// Whether an element can end up on a line, and so needs its action names read.
  static func mayRender(_ node: AxNode) -> Bool {
    hasText(node) || RoleKind.interactable.contains(node.role) || RoleKind.compact.contains(node.role)
  }

  static func states(_ node: AxNode) -> [String] {
    var states: [String] = []
    if node.role == "checkbox" || node.role == "radio" {
      switch node.value {
      case "1": states.append("checked")
      case "2": states.append("mixed")
      case "0": states.append("unchecked")
      default: break
      }
    }
    if node.enabled == false { states.append("disabled") }
    if node.focused == true { states.append("focused") }
    if node.selected == true { states.append("selected") }
    if node.expanded == true { states.append("expanded") }
    return states
  }

  static func line(_ node: AxNode, index: Int, depth: Int) -> String {
    var shortener = URLShortener()
    return line(node, index: index, depth: depth, urlShortener: &shortener)
  }

  static func line(_ node: AxNode, index: Int, depth: Int, urlShortener: inout URLShortener) -> String {
    let role = node.role.isEmpty ? "element" : node.role
    var head = "\(index) \(role)"
    let states = states(node)
    if !states.isEmpty { head += " (\(states.joined(separator: ", ")))" }
    var parts = [head]
    let rawLabel = label(node).flatMap { nonEmpty(sanitizeInline($0)) }
    let label = rawLabel.map { urlShortener.shortenText($0) }
    if let label { parts.append(escape(label)) }
    if let identifier = nonEmpty(node.identifier), label == nil { parts.append("Id: \(escape(identifier))") }
    let isToggle = node.role == "checkbox" || node.role == "radio"
    if let rawValue = nonEmpty(node.value), !isToggle, rawValue != rawLabel {
      let value = urlShortener.shortenText(rawValue)
      if value != label { parts.append("Value: \(escape(value))") }
    }
    if let help = nonEmpty(node.help) { parts.append("Help: \(escape(urlShortener.shortenText(help)))") }
    let secondary = secondaryActions(node).compactMap { nonEmpty(sanitizeInline($0)) }.map(escape)
    if !secondary.isEmpty { parts.append("Secondary Actions: \(secondary.joined(separator: ", "))") }
    if node.childrenTruncated { parts.append("…") }
    return String(repeating: "\t", count: min(depth, 24)) + parts.joined(separator: " ")
  }

  /// Returns what stands in for `node`: itself, its promoted children, or nothing.
  static func prune(_ node: AxNode) -> [AxNode] {
    var kept: [AxNode] = []
    for child in node.children { kept.append(contentsOf: prune(child)) }
    if !RoleKind.compact.contains(node.role) { kept = mergeTextRuns(kept) }
    var output = node
    output.children = kept
    let text = hasText(output)
    let secondary = secondaryActions(output)
    if kept.isEmpty {
      if let frame = output.frame, frame.width <= 0 || frame.height <= 0 { return [] }
      if text || RoleKind.interactable.contains(output.role) || !secondary.isEmpty { return [output] }
      return []
    }
    if RoleKind.containers.contains(output.role), !text, secondary.isEmpty { return kept }
    if RoleKind.compact.contains(output.role), label(output) != nil || nonEmpty(output.value) != nil { output.children = [] }
    return [output]
  }

  private static func text(of node: AxNode) -> String {
    [node.title, node.value].compactMap { nonEmpty($0) }.joined(separator: " ")
  }

  private static func mergeTextRuns(_ nodes: [AxNode]) -> [AxNode] {
    var output: [AxNode] = []
    var i = 0
    while i < nodes.count {
      guard RoleKind.textLike.contains(nodes[i].role), nodes[i].children.isEmpty else {
        output.append(nodes[i])
        i += 1
        continue
      }
      var end = i + 1
      while end < nodes.count, RoleKind.textLike.contains(nodes[end].role), nodes[end].children.isEmpty {
        end += 1
      }
      if end == i + 1 {
        // Leave single text nodes unmodified so SnapshotElement.signature matches the live AX element.
        output.append(nodes[i])
      } else {
        var merged = nodes[i]
        merged.role = "text"
        var parts = [text(of: nodes[i])]
        for j in (i + 1)..<end {
          parts.append(text(of: nodes[j]))
          if let before = merged.frame, let added = nodes[j].frame {
            merged.frame = before.union(added)
          }
        }
        merged.value = parts.filter { !$0.isEmpty }.joined(separator: " ")
        merged.title = nil
        output.append(merged)
      }
      i = end
    }
    return output
  }

  private static func subtreeCount(_ node: AxNode) -> Int {
    1 + node.children.reduce(0) { $0 + subtreeCount($1) }
  }

  private static func ensureExtraPathPrefix(_ node: AxNode, prefix: Int) -> AxNode {
    var updated = node
    if updated.path.first.map({ $0 < 0 }) != true {
      updated.path = [prefix] + updated.path
    }
    updated.children = updated.children.map { ensureExtraPathPrefix($0, prefix: prefix) }
    return updated
  }

  static func render(root: AxNode, extras: [AxNode] = [], limits: LimitsConfig) -> Rendered {
    let pruned = prune(root)
    // A root that was flattened keeps its place and attributes, so no promoted child is dropped.
    var top: AxNode
    if pruned.count == 1 {
      top = pruned[0]
    } else {
      top = root
      top.children = pruned
    }
    var rendered = Rendered()
    var shortener = URLShortener()

    func visit(_ node: AxNode, depth: Int, maxLines: Int, maxChars: Int) {
      guard rendered.lines.count < maxLines, rendered.characters < maxChars else {
        rendered.truncated = true
        rendered.omitted += subtreeCount(node)
        return
      }
      let index = rendered.elements.count
      var candidateBudget = shortener
      let line = TextRenderer.line(node, index: index, depth: depth, urlShortener: &candidateBudget)
      let extra = rendered.lines.isEmpty ? line.count : line.count + 1
      if rendered.characters + extra > maxChars {
        rendered.truncated = true
        rendered.omitted += subtreeCount(node)
        return
      }
      shortener = candidateBudget
      rendered.lines.append(line)
      rendered.characters += extra
      rendered.elements.append(SnapshotElement(
        index: index, path: node.path, role: node.role, identifier: node.identifier,
        title: node.title, description: node.description, help: node.help,
        frame: node.frame.map(Rect.init), actions: node.actions
      ))
      for child in node.children { visit(child, depth: depth + 1, maxLines: maxLines, maxChars: maxChars) }
    }

    visit(top, depth: 0, maxLines: limits.maxLines, maxChars: limits.maxChars)

    if !extras.isEmpty {
      // Allow a bounded extra allowance when the main window hit its budget so open popup menus
      // and popovers remain visible and clickable by element_index.
      let extrasMaxLines = rendered.truncated && limits.maxLines >= 20
        ? rendered.lines.count + min(60, limits.maxLines / 4)
        : limits.maxLines
      let extrasMaxChars = rendered.truncated && limits.maxChars >= 1024
        ? rendered.characters + min(4000, limits.maxChars / 4)
        : limits.maxChars
      for (idx, extraNode) in extras.enumerated() {
        let prefixed = ensureExtraPathPrefix(extraNode, prefix: -1 - idx)
        let prunedExtras = prune(prefixed)
        for item in prunedExtras {
          visit(item, depth: 1, maxLines: extrasMaxLines, maxChars: extrasMaxChars)
        }
      }
    }
    return rendered
  }

  /// Extracts `(indent, index, body)` from a rendered line like `"\t\t42 button Save"`,
  /// returning `indent + body` so structural comparison is resilient to element index shifts.
  private static func normalizedLine(_ line: String) -> (indent: Substring, normalized: String) {
    var cursor = line.startIndex
    while cursor < line.endIndex, line[cursor] == "\t" {
      cursor = line.index(after: cursor)
    }
    let indent = line[..<cursor]
    var digitEnd = cursor
    while digitEnd < line.endIndex, line[digitEnd].isASCII, line[digitEnd].isNumber {
      digitEnd = line.index(after: digitEnd)
    }
    if digitEnd > cursor, digitEnd < line.endIndex, line[digitEnd] == " " {
      let bodyStart = line.index(after: digitEnd)
      return (indent, String(indent) + String(line[bodyStart...]))
    }
    return (indent, line)
  }

  /// Computes a sorted list of `(prevIndex, currIndex)` anchors for unchanged normalized lines.
  /// Trims common prefix/suffix first; uses O(N*M) LCS DP on bounded windows and falls back to
  /// O(N+M) greedy monotonic matching on very large divergent diffs.
  private static func matchAnchors(prev: [String], curr: [String]) -> [(Int, Int)] {
    let n = prev.count
    let m = curr.count
    var prefix = 0
    while prefix < n, prefix < m, prev[prefix] == curr[prefix] {
      prefix += 1
    }
    var suffix = 0
    while suffix < (n - prefix), suffix < (m - prefix),
          prev[n - 1 - suffix] == curr[m - 1 - suffix]
    {
      suffix += 1
    }

    var anchors: [(Int, Int)] = []
    anchors.reserveCapacity(min(n, m))
    for i in 0..<prefix { anchors.append((i, i)) }

    let pMidCount = n - prefix - suffix
    let cMidCount = m - prefix - suffix
    if pMidCount > 0, cMidCount > 0 {
      if pMidCount * cMidCount <= 250_000 {
        let cols = cMidCount + 1
        var dp = [Int](repeating: 0, count: (pMidCount + 1) * cols)
        for i in stride(from: pMidCount - 1, through: 0, by: -1) {
          let pVal = prev[prefix + i]
          let row = i * cols
          let nextRow = (i + 1) * cols
          for j in stride(from: cMidCount - 1, through: 0, by: -1) {
            if pVal == curr[prefix + j] {
              dp[row + j] = dp[nextRow + j + 1] + 1
            } else {
              dp[row + j] = max(dp[nextRow + j], dp[row + j + 1])
            }
          }
        }
        var i = 0
        var j = 0
        while i < pMidCount, j < cMidCount {
          if prev[prefix + i] == curr[prefix + j] {
            anchors.append((prefix + i, prefix + j))
            i += 1
            j += 1
          } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
            i += 1
          } else {
            j += 1
          }
        }
      } else {
        // Greedy monotonic anchor matching for very large trees.
        var positions: [String: [Int]] = [:]
        for j in 0..<cMidCount {
          positions[curr[prefix + j], default: []].append(j)
        }
        var cursorPos: [String: Int] = [:]
        var lastJ = -1
        for i in 0..<pMidCount {
          let key = prev[prefix + i]
          guard let list = positions[key] else { continue }
          var idx = cursorPos[key] ?? 0
          while idx < list.count, list[idx] <= lastJ { idx += 1 }
          cursorPos[key] = idx
          if idx < list.count {
            let matchedJ = list[idx]
            anchors.append((prefix + i, prefix + matchedJ))
            lastJ = matchedJ
            cursorPos[key] = idx + 1
          }
        }
      }
    }

    for k in 0..<suffix {
      anchors.append((n - suffix + k, m - suffix + k))
    }
    return anchors
  }

  private static func appendRemovalRanges(_ indices: [Int], to diffLines: inout [String]) {
    guard !indices.isEmpty else { return }
    var start = indices[0]
    var end = indices[0]
    for idx in indices.dropFirst() {
      if idx == end + 1 {
        end = idx
      } else {
        diffLines.append(start == end ? "- [\(start)]" : "- [\(start)..\(end)]")
        start = idx
        end = idx
      }
    }
    diffLines.append(start == end ? "- [\(start)]" : "- [\(start)..\(end)]")
  }

  private static func structuralIdentity(_ element: SnapshotElement) -> String? {
    let keyPart = nonEmpty(element.identifier) ?? nonEmpty(element.title) ?? nonEmpty(element.description)
    guard let keyPart else { return nil }
    return "\(element.role)\u{1F}\(keyPart)"
  }

  /// Computes a structural Codex-style incremental diff between two snapshots of the same window.
  /// Matches unchanged lines by normalized content (ignoring shifting `[N]` indices) via LCS and
  /// pairs modified elements inside changed hunks by structural identity (`path` + `role` +
  /// `identifier`/`title`/`description`), so inserting a line near the top does not invalidate the
  /// rest of the diff. Falls back to `(fullText, false)` when windows differ, rendered lines are
  /// unavailable, or the diff is at least 75% as large as the full tree.
  static func diff(previous: Snapshot, current: Snapshot) -> (text: String, isDiff: Bool) {
    let currLines = current.renderedLines ?? []
    func fullTree() -> (String, Bool) { (currLines.joined(separator: "\n"), false) }
    guard previous.pid == current.pid,
          previous.bundleIdentifier == current.bundleIdentifier,
          previous.windowId == current.windowId,
          let prevLines = previous.renderedLines,
          !prevLines.isEmpty,
          !currLines.isEmpty
    else {
      return fullTree()
    }

    if prevLines == currLines {
      return ("[no changes since previous snapshot]", true)
    }

    let prevParsed = prevLines.map(normalizedLine)
    let currParsed = currLines.map(normalizedLine)
    let prevNorm = prevParsed.map(\.normalized)
    let currNorm = currParsed.map(\.normalized)
    let anchors = matchAnchors(prev: prevNorm, curr: currNorm)

    // Every unmatched current line must produce either + or ~. If this alone
    // triggers the fallback, skip all element pairing and diff formatting.
    if (currLines.count - anchors.count) * 4 >= currLines.count * 3 { return fullTree() }

    let hasElements = previous.elements.count == prevLines.count && current.elements.count == currLines.count
    var diffLines: [String] = []

    var prevCursor = 0
    var currCursor = 0
    let boundaries = anchors + [(prevLines.count, currLines.count)]

    for (anchorPrev, anchorCurr) in boundaries {
      let pRange = prevCursor..<anchorPrev
      let cRange = currCursor..<anchorCurr
      prevCursor = anchorPrev + 1
      currCursor = anchorCurr + 1

      if pRange.isEmpty && cRange.isEmpty { continue }
      if pRange.isEmpty {
        for c in cRange { diffLines.append("+ \(currLines[c])") }
        continue
      }
      if cRange.isEmpty {
        appendRemovalRanges(Array(pRange), to: &diffLines)
        continue
      }

      // Mixed hunk: pair modified elements by structural identity before classifying remaining
      // lines as additions (+) or removals (- [N] / - [N..M]).
      var matchedPrev = Set<Int>()
      var modifiedCurr = Set<Int>()

      if hasElements {
        // Each AX path normally names one element. Retain tree order for duplicates.
        let byPath = Dictionary(grouping: pRange, by: { previous.elements[$0].path })
        for c in cRange {
          let ce = current.elements[c]
          if let p = byPath[ce.path]?.first(where: { pIdx in
            let pe = previous.elements[pIdx]
            guard pe.role == ce.role, !matchedPrev.contains(pIdx) else { return false }
            if let pi = nonEmpty(pe.identifier), let ci = nonEmpty(ce.identifier), pi != ci { return false }
            return true
          }) {
            matchedPrev.insert(p)
            modifiedCurr.insert(c)
          }
        }

        // Match shifted elements once by identity. Reverse insertion lets popLast()
        // consume repeated labels in their original order, without rescanning the hunk.
        if modifiedCurr.count < cRange.count && matchedPrev.count < pRange.count {
          var byIdentity: [String: [Int]] = [:]
          for p in pRange.reversed() where !matchedPrev.contains(p) {
            if let key = structuralIdentity(previous.elements[p]) {
              byIdentity[key, default: []].append(p)
            }
          }
          for c in cRange where !modifiedCurr.contains(c) {
            if let key = structuralIdentity(current.elements[c]), let p = byIdentity[key]?.popLast() {
              matchedPrev.insert(p)
              modifiedCurr.insert(c)
            }
          }
        }
      }

      // Pass 3: pair remaining same-indent lines positionally inside the hunk when snapshots lack
      // element metadata or have anonymous elements at the same offset.
      let remainingPrev = pRange.filter { !matchedPrev.contains($0) }
      let remainingCurr = cRange.filter { !modifiedCurr.contains($0) }
      if !remainingPrev.isEmpty && !remainingCurr.isEmpty {
        for (p, c) in zip(remainingPrev, remainingCurr) {
          guard prevParsed[p].indent == currParsed[c].indent else { continue }
          if hasElements {
            let pe = previous.elements[p], ce = current.elements[c]
            guard pe.role == ce.role else { continue }
            // Different stable identifiers mean the old control was replaced.
            if let pi = nonEmpty(pe.identifier), let ci = nonEmpty(ce.identifier), pi != ci { continue }
          }
          matchedPrev.insert(p)
          modifiedCurr.insert(c)
        }
      }

      for c in cRange {
        if modifiedCurr.contains(c) {
          diffLines.append("~ \(currLines[c])")
        } else {
          diffLines.append("+ \(currLines[c])")
        }
      }
      let removed = pRange.filter { !matchedPrev.contains($0) }
      appendRemovalRanges(removed, to: &diffLines)
    }

    if diffLines.isEmpty {
      return ("[no changes since previous snapshot]", true)
    }

    if diffLines.count * 4 >= currLines.count * 3 {
      return fullTree()
    }

    let header = "[diff from previous snapshot; pass disable_diff=true for full tree]"
    return (([header] + diffLines).joined(separator: "\n"), true)
  }
}
