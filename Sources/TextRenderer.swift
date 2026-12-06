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
    let role = node.role.isEmpty ? "element" : node.role
    var head = "\(index) \(role)"
    let states = states(node)
    if !states.isEmpty { head += " (\(states.joined(separator: ", ")))" }
    var parts = [head]
    let label = label(node).flatMap { nonEmpty(sanitizeInline($0)) }
    if let label { parts.append(escape(label)) }
    if let identifier = nonEmpty(node.identifier), label == nil { parts.append("Id: \(escape(identifier))") }
    let isToggle = node.role == "checkbox" || node.role == "radio"
    if let value = nonEmpty(node.value), !isToggle, value != label { parts.append("Value: \(escape(value))") }
    if let help = nonEmpty(node.help) { parts.append("Help: \(escape(help))") }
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

  static func render(root: AxNode, limits: LimitsConfig) -> Rendered {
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
    func visit(_ node: AxNode, depth: Int) {
      let index = rendered.elements.count
      let line = TextRenderer.line(node, index: index, depth: depth)
      let extra = rendered.lines.isEmpty ? line.count : line.count + 1
      if rendered.lines.count >= limits.maxLines || rendered.characters + extra > limits.maxChars {
        rendered.truncated = true
        rendered.omitted += subtreeCount(node)
        return
      }
      rendered.lines.append(line)
      rendered.characters += extra
      rendered.elements.append(SnapshotElement(
        index: index, path: node.path, role: node.role, identifier: node.identifier,
        title: node.title, description: node.description, help: node.help,
        frame: node.frame.map(Rect.init), actions: node.actions
      ))
      for child in node.children { visit(child, depth: depth + 1) }
    }
    visit(top, depth: 0)
    return rendered
  }

  /// Computes a concise Codex-style incremental diff between two snapshots of the same window.
  /// Returns `(fullText, false)` when windows differ, rendered lines are unavailable, or the diff
  /// is at least 75% as large as the full tree.
  static func diff(previous: Snapshot, current: Snapshot) -> (text: String, isDiff: Bool) {
    let currLines = current.renderedLines ?? []
    let fullText = currLines.joined(separator: "\n")
    guard previous.windowId == current.windowId,
          let prevLines = previous.renderedLines,
          !prevLines.isEmpty,
          !currLines.isEmpty
    else {
      return (fullText, false)
    }

    if prevLines == currLines {
      return ("[no changes since previous snapshot]", true)
    }

    let prevPaths: Set<[Int]> = previous.elements.count == prevLines.count
      ? Set(previous.elements.map(\.path))
      : []
    let hasCurrPaths = current.elements.count == currLines.count

    var diffLines: [String] = []
    for i in 0..<currLines.count {
      if i < prevLines.count {
        if prevLines[i] == currLines[i] { continue }
        diffLines.append("~ \(currLines[i])")
      } else if hasCurrPaths, prevPaths.contains(current.elements[i].path) {
        diffLines.append("~ \(currLines[i])")
      } else {
        diffLines.append("+ \(currLines[i])")
      }
    }

    if prevLines.count > currLines.count {
      let start = currLines.count
      let end = prevLines.count - 1
      if start == end {
        diffLines.append("- [\(start)]")
      } else {
        diffLines.append("- [\(start)..\(end)]")
      }
    }

    if diffLines.isEmpty {
      return ("[no changes since previous snapshot]", true)
    }

    if diffLines.count * 4 >= currLines.count * 3 {
      return (fullText, false)
    }

    let header = "[diff from previous snapshot; pass disable_diff=true for full tree]"
    return (([header] + diffLines).joined(separator: "\n"), true)
  }
}
