import CoreGraphics
import Foundation
import AppKit

// The checks behind `freesky selftest`, by subject. They build their own trees, processes and
// files, so nothing here touches an app or needs a macOS grant.
extension SelfTest {
  static func roles(_ report: inout Report) {
    report.equal("role button", Ax.normalizeRole("AXPushButton"), "button")
    report.equal("role text", Ax.normalizeRole("AXStaticText"), "text")
    report.equal("role textarea", Ax.normalizeRole("AXTextArea"), "textarea")
    report.equal("role popup", Ax.normalizeRole("AXPopUpButton"), "popup")
    report.equal("role webarea", Ax.normalizeRole("AXWebArea"), "webarea")
    report.equal("role missing", Ax.normalizeRole(nil), "")
  }

  static func node(_ role: String, title: String? = nil, value: String? = nil, identifier: String? = nil, description: String? = nil, path: [Int] = [], frame: CGRect? = nil, actions: [String] = [], children: [AxNode] = []) -> AxNode {
    var node = AxNode(path: path)
    node.role = role
    node.title = title
    node.value = value
    node.identifier = identifier
    node.description = description
    node.frame = frame
    node.actions = actions
    node.children = children
    return node
  }

  static var sampleTree: AxNode {
    node("window", title: "Demo", frame: CGRect(x: 0, y: 0, width: 400, height: 300), children: [
      node("group", path: [0], frame: CGRect(x: 0, y: 0, width: 400, height: 300), children: [
        node("text", title: "User", path: [0, 0]),
        node("label", title: "name", path: [0, 1]),
      ]),
      node("button", title: "OK", path: [1], actions: ["AXPress"], children: [
        node("text", title: "OK", path: [1, 0]),
      ]),
      node("textfield", identifier: "field", path: [2], frame: CGRect(x: 10, y: 10, width: 100, height: 20)),
      node("button", title: "Hidden", path: [3], frame: CGRect(x: 0, y: 0, width: 0, height: 0), actions: ["AXPress"]),
      node("checkbox", title: "Tick", value: "1", path: [4]),
    ])
  }

  static func pruning(_ report: inout Report) {
    let rendered = TextRenderer.render(root: sampleTree, limits: LimitsConfig())
    report.equal("pruned line count", rendered.lines.count, 5)
    report.equal("window line", rendered.lines.first, "0 window Demo")
    report.equal("labels merge", rendered.lines.count > 1 ? rendered.lines[1] : nil, "\t1 text Value: User name")
    report.equal("a control's own title replaces its inner label", rendered.lines.count > 2 ? rendered.lines[2] : nil, "\t2 button OK")
    report.equal("identifier shown when there is no title", rendered.lines.count > 3 ? rendered.lines[3] : nil, "\t3 textfield Id: field")
    report.equal("checkbox state", rendered.lines.count > 4 ? rendered.lines[4] : nil, "\t4 checkbox (checked) Tick")
    report.check("not truncated", !rendered.truncated)
    report.equal("a flattened element keeps its path", rendered.elements.count > 1 ? rendered.elements[1].path : nil, [0, 0])
    report.equal("newline is escaped", TextRenderer.escape("a\nb\tc"), "a\\nb\\tc")
    report.equal("long text is cut", TextRenderer.escape(String(repeating: "x", count: 400)).count, TextRenderer.maxTextLength + 1)

    // A control without a title is named by what it is described as, like a window's close button.
    let described = TextRenderer.line(node("button", description: "close", path: []), index: 3, depth: 0)
    report.equal("description names a control without a title", described, "3 button close")

    // A single text/label node keeps its title and role unmodified so its signature stays stable.
    let singleTextTree = node("window", title: "Single", children: [
      node("text", title: "Status", path: [0]),
    ])
    let singleRendered = TextRenderer.render(root: singleTextTree, limits: LimitsConfig())
    report.equal("a single titled text node keeps its title", singleRendered.elements.count > 1 ? singleRendered.elements[1].title : nil, "Status")

    // A compact control with only an identifier (no label or value) keeps its text children.
    let idButtonTree = node("window", title: "IdBtn", children: [
      node("button", identifier: "submit_btn", path: [0], children: [
        node("text", title: "Submit", path: [0, 0]),
      ]),
    ])
    let idButtonRendered = TextRenderer.render(root: idButtonTree, limits: LimitsConfig())
    report.check("a button with only an identifier keeps its text child", idButtonRendered.lines.count == 3 && idButtonRendered.lines[2].contains("Submit"))

    // AXShowMenu is exposed as a Secondary Action (not filtered out as a primary action).
    let menuBtn = node("button", title: "Options", path: [0], actions: ["AXPress", "AXShowMenu"])
    report.equal("AXShowMenu is exposed in secondaryActions", TextRenderer.secondaryActions(menuBtn), ["AXShowMenu"])
    let menuLine = TextRenderer.line(menuBtn, index: 1, depth: 0)
    report.check("AXShowMenu appears in rendered Secondary Actions", menuLine.contains("Secondary Actions: AXShowMenu"))

    // Embedded CR/LF/CRLF newlines in labels and custom action names are collapsed into single spaces.
    let multilineNode = node(
      "button",
      title: "Line1\nLine2\r\n  Line3",
      path: [1],
      actions: ["AXPress", "Name:Copy\nTarget:0x123\r\nSelector:copy:"]
    )
    let sanitizedLine = TextRenderer.line(multilineNode, index: 2, depth: 0)
    report.check("embedded newlines in label are sanitized to single spaces", sanitizedLine.contains("2 button Line1 Line2 Line3"))
    report.check("embedded newlines in secondary action names are sanitized to single spaces", sanitizedLine.contains("Secondary Actions: Name:Copy Target:0x123 Selector:copy:"))
    report.check("rendered line contains no literal newlines", !sanitizedLine.contains("\n") && !sanitizedLine.contains("\r"))
  }

  static func textDiff(_ report: inout Report) {
    func snap(windowId: UInt32, lines: [String], paths: [[Int]]? = nil) -> Snapshot {
      var s = Snapshot(app: "Demo", bundleIdentifier: "io.freesky.demo", pid: 42, windowId: windowId, windowFrame: Rect(CGRect(x: 0, y: 0, width: 400, height: 300)))
      s.renderedLines = lines
      if let paths {
        s.elements = paths.enumerated().map { idx, path in
          SnapshotElement(index: idx, path: path, role: "text", identifier: nil, title: nil, help: nil, frame: nil, actions: [])
        }
      }
      return s
    }

    let baseLines = ["0 window Demo", "\t1 text A", "\t2 text B", "\t3 text C", "\t4 text D"]
    let base = snap(windowId: 10, lines: baseLines, paths: [[], [0], [1], [2], [3]])

    // Identical snapshots
    let same = TextRenderer.diff(previous: base, current: base)
    report.check("diff of identical snapshots reports no changes", same.isDiff && same.text == "[no changes since previous snapshot]")

    // Modified line (~)
    let modified = snap(windowId: 10, lines: ["0 window Demo", "\t1 text A", "\t2 text B2", "\t3 text C", "\t4 text D"], paths: [[], [0], [1], [2], [3]])
    let modDiff = TextRenderer.diff(previous: base, current: modified)
    report.check("diff marks modified line with ~", modDiff.isDiff && modDiff.text.contains("~ \t2 text B2") && !modDiff.text.contains("\t1 text A"))

    // Added line (+)
    let added = snap(windowId: 10, lines: baseLines + ["\t5 button Save"], paths: [[], [0], [1], [2], [3], [4]])
    let addDiff = TextRenderer.diff(previous: base, current: added)
    report.check("diff marks added line with +", addDiff.isDiff && addDiff.text.contains("+ \t5 button Save"))

    // Removed lines (- [N..M] and - [N])
    let removedRange = snap(windowId: 10, lines: ["0 window Demo", "\t1 text A", "\t2 text B"], paths: [[], [0], [1]])
    let remRangeDiff = TextRenderer.diff(previous: base, current: removedRange)
    report.check("diff marks removed range with - [N..M]", remRangeDiff.isDiff && remRangeDiff.text.contains("- [3..4]"))

    let removedSingle = snap(windowId: 10, lines: ["0 window Demo", "\t1 text A", "\t2 text B", "\t3 text C"], paths: [[], [0], [1], [2]])
    let remSingleDiff = TextRenderer.diff(previous: base, current: removedSingle)
    report.check("diff marks single removed line with - [N]", remSingleDiff.isDiff && remSingleDiff.text.contains("- [4]"))

    // Different window fallback
    let otherWindow = snap(windowId: 99, lines: baseLines)
    let winDiff = TextRenderer.diff(previous: base, current: otherWindow)
    report.check("diff falls back to full tree when window changes", !winDiff.isDiff && winDiff.text == baseLines.joined(separator: "\n"))

    var restarted = base
    restarted.pid += 1
    let restartedDiff = TextRenderer.diff(previous: base, current: restarted)
    report.check("reused window numbers across process restarts require a full tree",
      !restartedDiff.isDiff && restartedDiff.text == baseLines.joined(separator: "\n"))

    var prior = base
    prior.elements[2].identifier = "old"
    var replaced = modified
    replaced.elements[2].identifier = "new"
    let replacement = TextRenderer.diff(previous: prior, current: replaced)
    report.check("different identifiers at the same path are a replacement, not an update",
      replacement.isDiff && replacement.text.contains("+ \t2 text B2") && replacement.text.contains("- [2]"))

    // >= 75% changed fallback
    let mostlyChanged = snap(windowId: 10, lines: ["0 window Demo", "\t1 text X", "\t2 text Y", "\t3 text Z", "\t4 text W"])
    let fullFallback = TextRenderer.diff(previous: base, current: mostlyChanged)
    report.check("diff falls back to full tree when >=75% of lines changed", !fullFallback.isDiff && fullFallback.text == mostlyChanged.renderedLines?.joined(separator: "\n"))

    // Structural diff: top insertion shifts all subsequent element indices without invalidating unchanged rows.
    let bigPrevLines = [
      "0 window Demo",
      "\t1 text RowA",
      "\t2 text RowB",
      "\t3 text RowC",
      "\t4 text RowD",
      "\t5 text RowE",
      "\t6 button Save",
    ]
    let bigPrev = snap(windowId: 10, lines: bigPrevLines, paths: [[], [0], [1], [2], [3], [4], [5]])
    let topInsertedLines = [
      "0 window Demo",
      "\t1 text Banner",
      "\t2 text RowA",
      "\t3 text RowB",
      "\t4 text RowC",
      "\t5 text RowD",
      "\t6 text RowE",
      "\t7 button Save",
    ]
    let topInserted = snap(windowId: 10, lines: topInsertedLines, paths: [[], [99], [0], [1], [2], [3], [4], [5]])
    let topInsDiff = TextRenderer.diff(previous: bigPrev, current: topInserted)
    report.check(
      "structural diff handles top insertion with shifted indices",
      topInsDiff.isDiff
        && topInsDiff.text.contains("+ \t1 text Banner")
        && !topInsDiff.text.contains("RowA")
        && !topInsDiff.text.contains("Save")
    )

    // Structural diff: middle deletion emits only the deleted index and leaves shifted trailing lines unchanged.
    let midDeletedLines = [
      "0 window Demo",
      "\t1 text RowA",
      "\t2 text RowB",
      "\t3 text RowD",
      "\t4 text RowE",
      "\t5 button Save",
    ]
    let midDeleted = snap(windowId: 10, lines: midDeletedLines, paths: [[], [0], [1], [3], [4], [5]])
    let midDelDiff = TextRenderer.diff(previous: bigPrev, current: midDeleted)
    report.check(
      "structural diff handles middle deletion with shifted indices",
      midDelDiff.isDiff
        && midDelDiff.text.contains("- [3]")
        && !midDelDiff.text.contains("RowD")
        && !midDelDiff.text.contains("Save")
    )

    // Structural diff: top insertion combined with modifying a shifted element matches by path/identity (`~`).
    var shiftedModPrev = snap(windowId: 10, lines: bigPrevLines, paths: [[], [0], [1], [2], [3], [4], [5]])
    shiftedModPrev.elements[6] = SnapshotElement(index: 6, path: [5], role: "button", identifier: "save_btn", title: "Save", help: nil, frame: nil, actions: ["AXPress"])
    let shiftedModLines = [
      "0 window Demo",
      "\t1 text Banner",
      "\t2 text RowA",
      "\t3 text RowB",
      "\t4 text RowC",
      "\t5 text RowD",
      "\t6 text RowE",
      "\t7 button (disabled) Save",
    ]
    var shiftedModCurr = snap(windowId: 10, lines: shiftedModLines, paths: [[], [99], [0], [1], [2], [3], [4], [5]])
    shiftedModCurr.elements[7] = SnapshotElement(index: 7, path: [5], role: "button", identifier: "save_btn", title: "Save", help: nil, frame: nil, actions: ["AXPress"])
    var duplicatePrev = bigPrev
    var duplicateCurr = bigPrev
    for i in 1...2 {
      duplicatePrev.elements[i].title = "Feed"
      duplicateCurr.elements[i].path = [20 + i]
      duplicateCurr.elements[i].title = "Feed"
      duplicateCurr.renderedLines?[i] = "\t\(i) text new-\(i)"
    }
    let duplicateDiff = TextRenderer.diff(previous: duplicatePrev, current: duplicateCurr)
    report.check("shifted duplicate identities each consume one previous element",
      duplicateDiff.isDiff && duplicateDiff.text.contains("~ \t1 text new-1")
        && duplicateDiff.text.contains("~ \t2 text new-2") && !duplicateDiff.text.contains("- ["))

    let shiftedModDiff = TextRenderer.diff(previous: shiftedModPrev, current: shiftedModCurr)
    report.check(
      "structural diff pairs shifted modified element with ~ while omitting unchanged siblings",
      shiftedModDiff.isDiff
        && shiftedModDiff.text.contains("+ \t1 text Banner")
        && shiftedModDiff.text.contains("~ \t7 button (disabled) Save")
        && !shiftedModDiff.text.contains("RowA")
    )
  }

  static func urlShortening(_ report: inout Report) {
    var shortener = URLShortener(perURLLimit: 120, totalBudget: 1500)
    let shortURL = "https://example.com/docs/intro"
    report.equal("short URL stays unchanged", shortener.shortenURL(shortURL), shortURL)

    let fragURL = "https://example.com/docs/section/guide/getting-started-with-freesky-automation#very-long-anchor-fragment-that-pushes-over-one-hundred-twenty-characters"
    let fragShort = shortener.shortenURL(fragURL)
    report.check("long URL with fragment drops fragment first", fragShort == "https://example.com/docs/section/guide/getting-started-with-freesky-automation" && fragShort.count <= 120)

    let queryURL = "https://example.com/api/v2/resources/items/overview?token=abcdef1234567890&utm_source=very_long_tracking_source&utm_campaign=campaign_name_1234567890"
    let queryShort = shortener.shortenURL(queryURL)
    report.check("long URL with query drops query string", queryShort == "https://example.com/api/v2/resources/items/overview" && queryShort.count <= 120)

    let deepURL = "https://cdn.example.com/org/team/project/subproject/module/submodule/components/widgets/controls/buttons/primary/final-endpoint-name-here"
    let deepShort = shortener.shortenURL(deepURL)
    report.check(
      "long deep URL collapses middle segments with literal ellipsis (no percent-encoding)",
      deepShort.count <= 120 && deepShort.contains("/…/") && !deepShort.contains("%E2%80%A6") && deepShort.hasPrefix("https://cdn.example.com/") && deepShort.hasSuffix("final-endpoint-name-here")
    )

    var proseShortener = URLShortener()
    let prose = proseShortener.shortenText("See (\(deepURL)).")
    report.check("shortenText preserves surrounding prose and trailing punctuation", prose.hasPrefix("See (https://cdn.example.com/") && prose.hasSuffix(")."))

    var tight = URLShortener(perURLLimit: 80, totalBudget: 120)
    let u1 = tight.shortenURL("https://alpha.example.com/a/b/c/d/e/f/g/h/item-one-name-padded-to-fill-budget")
    let u2 = tight.shortenURL("https://beta.example.com/one/two/three/four/five/six/item-two-over-budget-long")
    let u3 = tight.shortenURL("https://gamma.example.com/one/two/three/four/five/six/item-three-after-budget-exhausted")
    report.check("total budget compacts subsequent URLs aggressively once exhausted", u1.count <= 80 && u2.count <= 80 && u3.count <= 48 && tight.usedChars > 0)

    let shortAnchor = "https://example.org/?q=7#intro"
    report.equal("a short link retains its query and fragment after budget exhaustion", tight.shortenURL(shortAnchor), shortAnchor)
    var strict = URLShortener(perURLLimit: 24, totalBudget: 32)
    _ = strict.shortenURL("https://example.org/")
    report.check("the soft budget never raises the per-URL limit", strict.shortenURL(deepURL).count <= 24)

    let linkNode = node("link", title: deepURL, path: [0])
    let renderedLine = TextRenderer.line(linkNode, index: 1, depth: 1)
    report.check("TextRenderer.line compacts long URLs in labels", renderedLine.contains("/…/") && !renderedLine.contains("%E2%80%A6"))
  }

  static func extrasRendering(_ report: inout Report) {
    let menu = node("menu", title: "Presets", path: [], frame: CGRect(x: 420, y: 120, width: 160, height: 90), children: [
      node("menuitem", title: "Default", path: [0], frame: CGRect(x: 420, y: 120, width: 160, height: 30), actions: ["AXPress"]),
      node("menuitem", title: "Dark", path: [1], frame: CGRect(x: 420, y: 150, width: 160, height: 30), actions: ["AXPress"]),
    ])
    let popover = node("popover", title: "Info", path: [], frame: CGRect(x: 440, y: 20, width: 120, height: 60), children: [
      node("button", title: "Dismiss", path: [0], frame: CGRect(x: 450, y: 30, width: 80, height: 24), actions: ["AXPress"]),
    ])
    let rendered = TextRenderer.render(root: sampleTree, extras: [menu, popover], limits: LimitsConfig())
    let menuEl = rendered.elements.first { $0.role == "menu" && $0.title == "Presets" }
    let darkEl = rendered.elements.first { $0.role == "menuitem" && $0.title == "Dark" }
    let dismissEl = rendered.elements.first { $0.role == "button" && $0.title == "Dismiss" }
    report.check(
      "render(root:extras:limits:) appends open menus and popovers with negative-prefixed paths",
      menuEl?.path == [-1] && darkEl?.path == [-1, 1] && dismissEl?.path == [-2, 0]
    )
    report.check(
      "extra elements appear in rendered lines with valid element indices",
      rendered.lines.contains { $0.contains("menuitem Dark") } && rendered.lines.contains { $0.contains("button Dismiss") }
    )

    // Snapshot.shownPart must not clip extra menu/popover elements (negative first path component) to windowFrame.
    let snap = Snapshot(app: "Demo", bundleIdentifier: nil, pid: 42, windowId: 7, windowFrame: Rect(x: 0, y: 0, width: 400, height: 300))
    var extraItem = AxNode()
    extraItem.path = [-1, 1]
    extraItem.frame = CGRect(x: 420, y: 150, width: 160, height: 30)
    report.equal("shownPart preserves extra menu/popover bounds outside parent window", snap.shownPart(of: extraItem), extraItem.frame)
  }

  static func budget(_ report: inout Report) {
    var limits = LimitsConfig()
    limits.maxLines = 2
    let limited = TextRenderer.render(root: sampleTree, limits: limits)
    report.check("line budget truncates", limited.truncated && limited.lines.count == 2 && limited.omitted == 3)
    limits = LimitsConfig()
    limits.maxChars = 20
    let narrow = TextRenderer.render(root: sampleTree, limits: limits)
    report.check("character budget truncates", narrow.truncated && narrow.lines.count >= 1 && narrow.omitted >= 1)
  }

  /// A command's options, the same words again in another process: an option the command does not
  /// have stops it, and `--text` is what `type` types while it is a switch on `state`.
  static func optionParsing(_ report: inout Report) {
    func parsed(_ words: [String]) -> FreeSky.Options? { try? FreeSky.Options(words) }
    let typed = parsed(["type", "--app", "x", "--index", "3", "--text", "hello freesky", "--foreground"])
    report.equal("type reads the text after --text", typed?.string("text"), "hello freesky")
    report.equal("type reads the index", typed?.int("index"), 3)
    report.check("type reads a switch", typed?.bool("foreground") == true && typed?.positional == ["type"])
    report.equal("paste reads a value written with =, even when it is true", parsed(["paste", "--app", "x", "--text=true"])?.string("text"), "true")
    report.check("--text is a switch on state", parsed(["state", "--app", "x", "--text"])?.bool("text") == true)
    report.check("a switch takes an explicit false", parsed(["click", "--app", "x", "--foreground=false"])?.bool("foreground") == false)
    report.check("an option the command does not have is refused", parsed(["click", "--app", "x", "--lines", "5"]) == nil)
    report.check("an option written with = is checked too", parsed(["type", "--apb=x", "--text", "y"]) == nil)
    report.check("an option without its value is refused", parsed(["type", "--app", "x", "--text"]) == nil)
    report.check("an empty value is a value", parsed(["set-value", "--app", "x", "--index", "1", "--value", ""])?.values["value"] == "")
    report.check("--pretty is accepted on subcommands", parsed(["doctor", "--pretty"])?.bool("pretty") == true && parsed(["apps", "--pretty"])?.bool("pretty") == true)
    report.check("--help is accepted on subcommands", parsed(["click", "--app", "x", "--help"])?.bool("help") == true)
    report.check("--foreground false yields optionalBool false", parsed(["click", "--app", "x", "--foreground", "false"])?.optionalBool("foreground") == false && parsed(["click", "--app", "x"])?.optionalBool("foreground") == nil)
    report.check("unknown single-dash flag is rejected", parsed(["apps", "-x"]) == nil)
    report.equal("callers mode parses positional arguments", parsed(["callers", "mode", "open"])?.positional, ["callers", "mode", "open"])
    let clickOpts = parsed(["click", "--app", "x", "--key", "Control_L", "--duration", "0.5"])
    report.check("click accepts --key and --duration", clickOpts?.string("key") == "Control_L" && (try? clickOpts?.parsedDouble("duration")) == 0.5)
    let pressOpts = parsed(["press", "--app", "x", "--key", "a", "--duration", "0.25"])
    report.check("press accepts --duration", pressOpts?.string("key") == "a" && (try? pressOpts?.parsedDouble("duration")) == 0.25)
    let scrollOpts = parsed(["scroll", "--app", "x", "--direction", "down", "--pages", "0.5"])
    report.check("scroll accepts fractional --pages", (try? scrollOpts?.parsedDouble("pages")) == 0.5)
    let pasteMdOpts = parsed(["paste", "--app", "x", "--text", "**hi**", "--format", "md"])
    report.check("paste accepts --format md", pasteMdOpts?.string("format") == "md")
    report.check("state accepts --diff, --no-diff, and --settle",
      parsed(["state", "--app", "x", "--diff"])?.optionalBool("diff") == true
        && parsed(["state", "--app", "x", "--no-diff"])?.bool("no-diff") == true
        && parsed(["state", "--app", "x", "--settle"])?.bool("settle") == true
    )
    report.check("set-value accepts --submit and --no-submit",
      parsed(["set-value", "--app", "x", "--index", "1", "--value", "q", "--submit"])?.optionalBool("submit") == true
        && parsed(["set-value", "--app", "x", "--index", "1", "--value", "q", "--no-submit"])?.bool("no-submit") == true
    )
    report.equal("apps approval prompt parses positionals", parsed(["apps", "approval", "prompt"])?.positional, ["apps", "approval", "prompt"])
    report.equal("apps approval none parses positionals", parsed(["apps", "approval", "none"])?.positional, ["apps", "approval", "none"])
    let undocumented = FreeSky.Options.table.flatMap { command, spec in (spec.values + spec.switches).filter { !FreeSky.usage.contains("--\($0)") }.map { "\(command) --\($0)" } }
    report.equal("every option is in the usage", undocumented, [])
  }

  static func keys(_ report: inout Report) {
    func key(_ name: String) -> KeySpec? { try? Keys.spec(name) }
    report.equal("Return", key("Return")?.code, 0x24)
    report.equal("super+c code", key("super+c")?.code, 0x08)
    report.equal("super+c command flag", key("super+c")?.flags.contains(.maskCommand), true)
    report.equal("KP_0", key("KP_0")?.code, 0x52)
    report.equal("Delete is forward delete", key("Delete")?.code, 0x75)
    // Every character key, as HIToolbox's Events.h numbers it (kVK_ANSI_*).
    let eventsDotH: [String: UInt16] = [
      "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
      "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
      "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E,
      "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
      "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
    ]
    let wrong = eventsDotH.filter { key($0.key)?.code != CGKeyCode($0.value) }.keys.sorted()
    report.equal("every character key has its kVK_ANSI_ code", wrong, [])
    let capitals = "abcdefghijklmnopqrstuvwxyz".filter { name in
      let upper = key(String(name).uppercased())
      return upper?.code != key(String(name))?.code || upper?.flags.contains(.maskShift) != true || key(String(name))?.flags.isEmpty != true
    }
    report.equal("a capital letter is Shift on the same key", capitals, "")
    let shiftedSymbols = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`"]
    let unshifted = shiftedSymbols.filter { symbol, base in key(symbol)?.code != key(base)?.code || key(symbol)?.flags.contains(.maskShift) != true }.keys.sorted()
    report.equal("a shifted symbol is Shift on its key", unshifted, [])
    report.check("a symbol key answers to its xdotool name", key("bracketleft")?.code == 0x21 && key("apostrophe")?.code == 0x27 && key("plus")?.code == 0x18 && key("plus")?.flags.contains(.maskShift) == true)
    report.check("ctrl+alt+Delete", key("ctrl+alt+Delete")?.flags.contains([.maskControl, .maskAlternate]) == true)
    report.check("plus is shifted", key("plus")?.code == 0x18 && key("plus")?.flags.contains(.maskShift) == true)
    report.check("F1 carries the function flag", key("F1")?.flags.contains(.maskSecondaryFn) == true)
    report.check("a non-ASCII key is typed as text", key("é")?.unicode == "é")
    report.check("a literal space key maps to Space", key(" ")?.code == 0x31)
    report.check("a dangling modifier '+' is rejected", key("super+") == nil)
    report.check("standalone modifier name is supported", key("shift_l")?.code == 0x38)
    report.check("a multi-scalar grapheme is typed as text", key("👨‍👩‍👧‍👦")?.unicode == "👨‍👩‍👧‍👦")
    report.check("unknown key is rejected", key("nosuchkey") == nil)
    report.check("unknown modifier is rejected", (try? Keys.flags(forModifiers: "hyper")) == nil)

    // Codex / X11 modifier names and whitespace around '+'
    report.check("Control_L+a parses control modifier and 'a'", key("Control_L+a")?.code == 0x00 && key("Control_L+a")?.flags == [.maskControl])
    report.check("Super_L+d parses command modifier and 'd'", key("Super_L+d")?.code == 0x02 && key("Super_L+d")?.flags == [.maskCommand])
    report.check("super + c trims spaces around '+'", key("super + c")?.code == 0x08 && key("super + c")?.flags == [.maskCommand])
    report.check("Shift_L+a parses shift modifier and 'a'", key("Shift_L+a")?.code == 0x00 && key("Shift_L+a")?.flags == [.maskShift])
    report.check("super + + parses shifted '+' with command", key("super + +")?.code == 0x18 && key("super + +")?.flags.contains([.maskCommand, .maskShift]) == true)

    // Keys.resolveHeldKey: modifier-only vs regular key vs empty
    let heldNone = try? Keys.resolveHeldKey(nil)
    report.check("resolveHeldKey(nil) returns empty flags and nil key", heldNone?.flags.isEmpty == true && heldNone?.key == nil)
    let heldModOnly = try? Keys.resolveHeldKey("Control_L + Shift_L")
    report.check("resolveHeldKey modifier-only returns flags and nil key", heldModOnly?.flags == [.maskControl, .maskShift] && heldModOnly?.key == nil)
    let heldRegular = try? Keys.resolveHeldKey("a")
    report.check("resolveHeldKey regular key returns key spec", heldRegular?.flags.isEmpty == true && heldRegular?.key?.code == 0x00)
    let heldCombo = try? Keys.resolveHeldKey("super + a")
    report.check("resolveHeldKey combo returns flags and key spec", heldCombo?.flags == [.maskCommand] && heldCombo?.key?.code == 0x00)
    // The key events of a key or shortcut in order: the virtual key, and the modifiers held as it goes down or up.
    func presses(_ name: String) -> [String] {
      guard let spec = try? Keys.spec(name) else { return [] }
      let names: [(CGEventFlags, String)] = [(.maskCommand, "cmd"), (.maskControl, "ctrl"), (.maskAlternate, "alt"), (.maskShift, "shift"), (.maskSecondaryFn, "fn"), (.maskNumericPad, "pad")]
      return Input.keySteps(spec).compactMap { step in
        guard case .event(let event) = step, event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged else { return nil }
        return "\(event.getIntegerValueField(.keyboardEventKeycode)):\(names.filter { event.flags.contains($0.0) }.map { $0.1 }.joined(separator: "+"))"
      }
    }
    report.equal("a plain key is one press", presses("Return"), ["36:", "36:"])
    // A modifier is pressed before the key and released after it, each as an event of its own: set on the
    // key's events alone, the flag stays set for everything posted later.
    report.equal("a shortcut presses its modifier first and releases it last", presses("super+c"), ["55:cmd", "8:cmd", "8:cmd", "55:"])
    report.equal("two modifiers are released in reverse order", presses("ctrl+alt+Delete"), ["59:ctrl", "58:ctrl+alt", "117:ctrl+alt", "117:ctrl+alt", "58:ctrl", "59:"])
    report.equal("a capital letter releases Shift", presses("A"), ["56:shift", "0:shift", "0:shift", "56:"])
    report.equal("a function key releases fn", presses("F1"), ["63:fn", "122:fn", "122:fn", "63:"])
    report.equal("a keypad key is let go again without the keypad flag", presses("KP_1"), ["83:pad", "83:pad", "83:"])
  }

  /// What the event layer makes for an app in the background, where the app is told about the
  /// modifier keys instead of being sent their keys.
  static func posting(_ report: inout Report) {
    func shape(_ events: [CGEvent]) -> [String] {
      let names: [(CGEventFlags, String)] = [(.maskCommand, "cmd"), (.maskControl, "ctrl"), (.maskAlternate, "alt"), (.maskShift, "shift")]
      return events.map { event in
        let held = names.filter { event.flags.contains($0.0) }.map { $0.1 }.joined(separator: "+")
        switch event.type {
        case .flagsChanged: return "flags(\(held))"
        case .keyDown: return "down\(event.getIntegerValueField(.keyboardEventKeycode))(\(held))"
        case .keyUp: return "up\(event.getIntegerValueField(.keyboardEventKeycode))(\(held))"
        default: return "\(event.type.rawValue)"
        }
      }
    }
    let a = KeyPress(keyCode: 0, flags: [], string: "a"), capitalA = KeyPress(keyCode: 0, flags: .maskShift, string: "A"), g = KeyPress(keyCode: 5, flags: [], string: "g")
    // A stretch of text with one capital letter: Shift is held for that key alone, not for its neighbours.
    report.equal(
      "a key that needs no modifier goes with none held, also between others that do",
      shape(SynthesizedEvent.keys([a, capitalA, g]).events),
      ["down0()", "up0()", "flags(shift)", "down0(shift)", "up0(shift)", "flags()", "down5()", "up5()"]
    )
    report.equal(
      "a shortcut is told as held and let go",
      shape(SynthesizedEvent.keys([KeyPress(keyCode: 8, flags: .maskCommand, string: "c")]).events),
      ["flags(cmd)", "down8(cmd)", "up8(cmd)", "flags()"]
    )
    report.equal("a key pressed with fn carries it on the key, not as a held modifier", shape(SynthesizedEvent.keys([KeyPress(keyCode: 122, modifiers: 0, string: "\u{F704}")], flags: [.maskSecondaryFn]).events), ["down122()", "up122()"])

    // Which keys type a text: whatever the selected layout, the parts put together are the text.
    let text = "a中b~\n"
    var putTogether = ""
    var kinds: [String] = []
    for part in KeyTranslation.parts(for: text) {
      switch part {
      case .keys(let presses):
        kinds.append("keys")
        putTogether += presses.map(\.string).joined()
      case .text(let own):
        kinds.append("text")
        putTogether += own
      }
    }
    report.check("the parts of a text are the text, whatever the layout", putTogether == text.replacingOccurrences(of: "\n", with: "\r") || putTogether == text)
    report.check("a character no key of any layout types is text of its own", kinds.count >= 2 && kinds.contains("text"))
    let crlfParts = KeyTranslation.parts(for: "a\r\nb😀")
    let crlfText = crlfParts.map { part -> String in
      switch part {
      case .keys(let presses): return presses.map(\.string).joined()
      case .text(let own): return own
      }
    }.joined()
    report.check("CRLF is normalized and emoji stays intact", crlfText == "a\rb😀" || crlfText == "a\nb😀")

    // A pointer event says which window it belongs to and where in the window it is.
    let window = SynthesizedEvent.Window(id: 7, frame: CGRect(x: 240, y: 528, width: 440, height: 312))
    guard let down = SynthesizedEvent.pointer(.down, button: .left, at: CGPoint(x: 340, y: 640), number: 1, clicks: 1, flags: [], window: window) else {
      report.check("a pointer event is made", false)
      return
    }
    let named = [51, 91, 92].map { down.getIntegerValueField(SynthesizedEvent.field(UInt32($0))) }
    report.equal("a pointer event names its window", named, [7, 7, 7])
    report.equal("a pointer event is where it is in the window", [down.location.x, down.location.y], [100, 112])
    report.equal("a double click counts to two", SynthesizedEvent.click(at: .zero, button: .left, number: 3, count: 2, flags: [], window: nil).map { $0.getIntegerValueField(.mouseEventClickState) }, [2, 2])

    // The notifications, by the numbers the system uses for them.
    let activated = try? SynthesizedEvent.appActivated(window: nil), deactivated = try? SynthesizedEvent.appDeactivated()
    report.check(
      "the app became active, and stopped being active",
      // Type 13 is the one AppKit defines itself, `NSAppKitDefined`.
      activated?.type.rawValue == 13 && deactivated?.type.rawValue == 13
    )
    let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
    report.equal("a notice without a window carries no modifier", activated?.flags.intersection(modifiers), [])
    let namedNotice = try? SynthesizedEvent.appActivated(window: window)
    report.equal("a notice that names a window carries Control and Option", namedNotice?.flags.intersection(modifiers), [.maskControl, .maskAlternate])
    report.equal("a notice names its window", namedNotice?.getIntegerValueField(SynthesizedEvent.field(51)), 7)

    // SynthesizedEvent cross-process magicUserData tagging & isOwnEvent detection.
    let scrollEvent = SynthesizedEvent.scroll(at: CGPoint(x: 340, y: 640), vertical: -3, horizontal: 0, window: window)
    let returnedNotice = try? SynthesizedEvent.keyFocusReturned()
    let taggedSamples: [CGEvent] = SynthesizedEvent.keys([a, capitalA]).events
      + [down]
      + [scrollEvent, activated, deactivated, namedNotice, returnedNotice].compactMap { $0 }
    report.check(
      "every synthesized event carries magicUserData and passes isOwnEvent",
      !taggedSamples.isEmpty && taggedSamples.allSatisfy {
        $0.getIntegerValueField(.eventSourceUserData) == SynthesizedEvent.magicUserData && SynthesizedEvent.isOwnEvent($0)
      }
    )
    if let foreign = CGEvent(source: nil), let crossProcess = CGEvent(source: nil) {
      foreign.setIntegerValueField(SynthesizedEvent.field(41), value: Int64(getpid()) + 99999)
      report.check("an untagged event from another PID is not recognized as own event", !SynthesizedEvent.isOwnEvent(foreign))
      foreign.setIntegerValueField(SynthesizedEvent.field(41), value: Int64(getpid()))
      report.check("an untagged event from this PID is recognized as own event", SynthesizedEvent.isOwnEvent(foreign))
      crossProcess.setIntegerValueField(SynthesizedEvent.field(41), value: Int64(getpid()) + 99999)
      SynthesizedEvent.tag(crossProcess)
      report.check("SynthesizedEvent.tag stamps magicUserData for cross-process detection", SynthesizedEvent.isOwnEvent(crossProcess))
    } else {
      report.check("CGEvent(source: nil) succeeds for isOwnEvent check", false)
    }
  }

  static func matching(_ report: inout Report) {
    report.check("bundle wildcard", Match.bundle("com.agilebits.*", ["com.agilebits.onepassword7"]))
    report.check("bundle exact", Match.bundle("com.apple.loginwindow", [nil, "com.apple.loginwindow"]))
    report.check("bundle mismatch", !Match.bundle("com.apple.*", ["com.openai.codex"]))
    report.check("empty entry matches nothing", !Match.bundle(" ", ["x"]))

    // A system that shows apps in another language still carries their names as written in the bundle.
    let settings = URL(fileURLWithPath: "/System/Applications/System Settings.app")
    report.check("a bundle answers to its file name and to its own name", Apps.names(ofBundle: settings).isSuperset(of: ["system settings"]))
    var denied = AppConfig()
    denied.apps.deny = ["System Settings"]
    do {
      try AppPolicy.check(denied, appAt: settings)
      report.check("a denied app is refused by any of its names", false)
    } catch {
      report.equal("a denied app is refused by any of its names", (error as? FreeSkyError)?.code, "appNotAllowed")
    }
    var allowed = AppConfig()
    allowed.apps.deny = []
    allowed.apps.allow = ["System Settings"]
    report.check("an allowed app is admitted by any of its names", (try? AppPolicy.check(allowed, appAt: settings)) != nil)

    // Only a read the app did not answer in time is worth repeating.
    report.check(
      "only a timeout counts as one",
      FreeSkyError("accessibilityError", "x", details: ["ax_error": -25204]).timedOut
        && !FreeSkyError("accessibilityError", "x", details: ["ax_error": -25211]).timedOut
        && !FreeSkyError("actionFailed", "x", details: ["ax_error": -25204]).timedOut
    )
  }

  static func callers(_ report: inout Report) {
    let agent = ProcessFacts(pid: 200, ppid: 1, executable: "/Applications/Agent.app/Contents/MacOS/Agent", bundleIdentifier: "com.example.agent", name: "Agent")
    let shell = ProcessFacts(pid: 110, ppid: 200, executable: "/bin/zsh", bundleIdentifier: nil, name: "zsh")
    let me = ProcessFacts(pid: 111, ppid: 110, executable: "/opt/freesky", bundleIdentifier: nil, name: "freesky")
    let launchd = ProcessFacts(pid: 1, ppid: 0, executable: "/sbin/launchd", bundleIdentifier: nil, name: "launchd")
    var config = AppConfig()
    report.equal("the default is open mode with an empty allowlist", config.callers.mode + ":\(config.callers.allow.count)", "open:0")
    config.callers.mode = "open"
    report.check("open mode admits", Callers.evaluate(config, chain: [me, shell, agent], own: "/opt/freesky") == nil)
    config.callers.mode = "allowlist"
    config.callers.allow = ["com.example.agent"]
    report.check("an allowlisted ancestor admits", Callers.evaluate(config, chain: [me, shell, agent], own: "/opt/freesky") == nil)
    let denied = Callers.evaluate(config, chain: [me, shell], own: "/opt/freesky")
    report.equal("an unlisted caller is denied", denied?.code, "callerNotAllowed")
    report.equal("the denial shows the allowlist", denied?.details?["allow"] as? [String], ["com.example.agent"])
    report.check("path entry admits a directory", Callers.entry("/bin", matches: shell))
    report.check("path entry does not admit others", !Callers.entry("/opt/other/bin", matches: shell))
    config.callers.allow = ["/opt/freesky"]
    report.check("FreeSky itself is never the reason to admit", Callers.evaluate(config, chain: [me, shell], own: "/opt/freesky") != nil)
    // The detached instance is started by launchd, which opens no one's way in.
    let direct = Callers.evaluate(config, chain: [me, launchd], own: "/opt/freesky")
    report.check("launchd is the system, not a caller", direct?.code == "callerNotAllowed" && direct?.details?["allow"] as? [String] == ["/opt/freesky"])
  }

  static func configuration(_ report: inout Report) {
    let partial: AppConfig?
    do { partial = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"callers":{"mode":"open"},"limits":{"maxLines":50}}"#.utf8)) } catch { partial = nil }
    report.equal("partial config: mode", partial?.callers.mode, "open")
    report.equal("partial config: limit", partial?.limits.maxLines, 50)
    report.equal("partial config: defaults kept", partial?.limits.maxChars, 40000)
    report.check("the login window is denied by default", partial?.apps.deny.contains("com.apple.loginwindow") == true)
    report.check("LocalAuthentication UIAgent is denied by default", partial?.apps.deny.contains("com.apple.LocalAuthentication.UIAgent") == true)
    let nonFinite = String(decoding: Json.render(["x": Double.nan, "y": Double.infinity, "ok": true]), as: UTF8.self)
    report.check("non-finite floats do not collapse Json.render", nonFinite.contains("\"ok\":true") && !nonFinite.contains("nan"))

    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("freesky-selftest-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let bad = Paths(root: scratch, configFile: scratch.appendingPathComponent("config.json"))
    try? Data("{not json".utf8).write(to: bad.configFile)
    do {
      _ = try AppConfig.load(bad)
      report.check("an invalid config is reported", false)
    } catch {
      report.equal("an invalid config is reported", (error as? FreeSkyError)?.code, "configurationInvalid")
    }
    let saved = try? AppConfig.update(bad) { $0.ui.visualIndicator.toggle() }
    report.check("an invalid config stays recoverable after a failed change",
      saved == nil && (try? Data(contentsOf: bad.configFile)) == Data("{not json".utf8))
    let fresh = Paths(root: scratch.appendingPathComponent("fresh", isDirectory: true), configFile: scratch.appendingPathComponent("fresh/config.json"))
    let created: AppConfig?
    do { created = try AppConfig.load(fresh) } catch { created = nil }
    report.check("the first run writes the defaults", FileManager.default.fileExists(atPath: fresh.configFile.path) && created?.callers.mode == "open")
    if let switched = try? Commands.setCallerMode(fresh, "allowlist") {
      report.equal("setCallerMode switches to allowlist", switched["mode"] as? String, "allowlist")
      report.equal("reloaded config reflects allowlist mode", (try? AppConfig.load(fresh))?.callers.mode, "allowlist")
    } else {
      report.check("setCallerMode switches to allowlist", false)
    }
    if let reopened = try? Commands.setCallerMode(fresh, "OPEN") {
      report.equal("setCallerMode normalizes case to open", reopened["mode"] as? String, "open")
    } else {
      report.check("setCallerMode normalizes case to open", false)
    }

    // ErrorCode new P3 codes
    report.equal("ErrorCode.userStoppedSession rawValue", ErrorCode.userStoppedSession.rawValue, "userStoppedSession")
    report.equal("ErrorCode.userIntervened rawValue", ErrorCode.userIntervened.rawValue, "userIntervened")
    report.equal("ErrorCode.appApprovalDenied rawValue", ErrorCode.appApprovalDenied.rawValue, "appApprovalDenied")
    report.equal("FreeSkyError(ErrorCode) populates code", FreeSkyError(.userStoppedSession, "stopped").code, "userStoppedSession")

    // Legacy AppConfig decoding keeps new P2/P3 defaults
    let legacyJson = #"{"callers":{"mode":"open"},"apps":{"deny":["com.example.x"]},"input":{"foregroundFallback":true}}"#
    let legacy = try? JSONDecoder().decode(AppConfig.self, from: Data(legacyJson.utf8))
    report.equal("legacy config apps.approval defaults to none", legacy?.apps.approval, "none")
    report.equal("legacy config apps.approved defaults to empty", legacy?.apps.approved, [])
    report.check("legacy config input P2 booleans default to true",
      legacy?.input.foregroundFallback == true
        && legacy?.input.autosubmitSearchFields == true
        && legacy?.input.autoScrollToVisible == true
        && legacy?.input.waitForSettle == true
    )
    report.check("legacy config ui defaults to all true",
      legacy?.ui.visualIndicator == true && legacy?.ui.escToAbort == true && legacy?.ui.detectUserIntervention == true
    )
    let promptCfg = try? JSONDecoder().decode(AppConfig.self, from: Data(#"{"apps":{"approval":"PROMPT","approved":["com.apple.TextEdit"]}}"#.utf8))
    report.check("apps.approval normalizes case and preserves approved list", promptCfg?.apps.approval == "prompt" && promptCfg?.apps.approved == ["com.apple.TextEdit"])
    let badApproval = try? JSONDecoder().decode(AppConfig.self, from: Data(#"{"apps":{"approval":"always"}}"#.utf8))
    report.check("invalid apps.approval value is rejected", badApproval == nil)

    // Commands.setAppApproval persists and normalizes
    if let enabled = try? Commands.setAppApproval("PROMPT", paths: fresh) {
      report.check("setAppApproval enables prompt mode", enabled["approval"] as? String == "prompt" && (try? AppConfig.load(fresh))?.apps.approval == "prompt")
    } else {
      report.check("setAppApproval enables prompt mode", false)
    }
    if let disabled = try? Commands.setAppApproval("none", paths: fresh) {
      report.check("setAppApproval disables prompt mode", disabled["approval"] as? String == "none" && (try? AppConfig.load(fresh))?.apps.approval == "none")
    } else {
      report.check("setAppApproval disables prompt mode", false)
    }
    do {
      _ = try Commands.setAppApproval("bogus", paths: fresh)
      report.check("setAppApproval rejects invalid mode", false)
    } catch {
      report.equal("setAppApproval rejects invalid mode", (error as? FreeSkyError)?.code, "invalidArgument")
    }

    // ActivityState write/read/clear with 0600 permissions
    let actUrl = fresh.activity
    let sampleAct = ActivityState(active: true, appName: "TextEdit", bundleId: "com.apple.TextEdit", pid: 1234, action: "paste", updatedAt: 1700000000)
    ActivityState.write(sampleAct, to: actUrl)
    let perms = (try? FileManager.default.attributesOfItem(atPath: actUrl.path)[.posixPermissions] as? NSNumber)?.intValue
    report.equal("ActivityState file has 0600 permissions", perms, 0o600)
    let readBack = ActivityState.read(from: actUrl)
    report.check("ActivityState round trip preserves fields",
      readBack?.active == true && readBack?.appName == "TextEdit" && readBack?.bundleId == "com.apple.TextEdit"
        && readBack?.pid == 1234 && readBack?.action == "paste" && readBack?.updatedAt == 1700000000
    )
    ActivityState.clear(at: actUrl)
    report.check("ActivityState.clear removes file and read returns nil", !FileManager.default.fileExists(atPath: actUrl.path) && ActivityState.read(from: actUrl) == nil)
  }

  /// The belief an app is told it is in front, as Codex's enforcer keeps it. The events are read in
  /// place of being posted: `type/subtype/window`.
  static func focus(_ report: inout Report) {
    var sent: [String] = []
    let send: (pid_t, CGEvent) -> Void = { _, event in
      let ns = NSEvent(cgEvent: event)
      sent.append("\(event.type.rawValue)/\(Int64(ns?.subtype.rawValue ?? 0))/w\(ns?.windowNumber ?? -1)")
    }
    let window = SynthesizedEvent.Window(id: 7, frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    do {
      let kept = AppFocus(pid: 42, isActive: false, watching: false, send: send)
      sent = []
      report.check("an app told nothing yet is told it became active", try kept.enforce(window: window, point: CGPoint(x: 30, y: 10)))
      report.equal("the notice names the window and the click at the activation point follows", sent, ["13/1/w7", "1/3/w7", "2/3/w7"])
      sent = []
      report.check("an app that believes it is in front and has the keyboard is told nothing more", (try kept.enforce(window: window, point: nil)) == false && sent.isEmpty)
      kept.lostFocus()
      sent = []
      report.check("one that was told since that the keyboard was taken from it is told the keyboard is its again", try kept.enforce(window: window, point: CGPoint(x: 30, y: 10)))
      report.equal("by that notice alone, with no activation and no click", sent, ["21/-32768/w0"])
      sent = []
      report.check("and then nothing more", (try kept.enforce(window: nil, point: nil)) == false && sent.isEmpty)
      kept.frontmostChanged(active: true)
      kept.frontmostChanged(active: false)
      sent = []
      report.check("an app the system told it stopped being in front is told it became active again", try kept.enforce(window: window, point: nil))
      report.equal("by the notice alone when nowhere to click is given", sent, ["13/1/w7"])

      // What the window server really tells the app, as the tap on what it is given brings it.
      sent = []
      let told = AppFocus(pid: 45, isActive: false, watching: false, send: send)
      try told.enforce(window: nil, point: nil)
      sent = []
      try told.enforce(window: nil, point: nil)
      report.check("a notice FreeSky is not told of leaves the belief alone", sent.isEmpty)
      told.told(CGEventType(rawValue: 13)!, try SynthesizedEvent.appDeactivated())
      sent = []
      report.check("an app the window server told it stopped being active is told it became active again", try told.enforce(window: nil, point: nil))
      let ended = KeyFocus.beliefs(after: 20, subtype: nil), began = KeyFocus.beliefs(after: 19, subtype: nil)
      report.check("a gesture ending in the app says it is active and has the keyboard", ended?.active == true && ended?.focus == true)
      report.check("one beginning in it, or a notice that it stopped being active, ends both",
        began?.active == false && began?.focus == false && KeyFocus.beliefs(after: 13, subtype: 2)?.active == false && KeyFocus.beliefs(after: 13, subtype: 2)?.focus == false)
      report.check("any other notice, or a key, says nothing", KeyFocus.beliefs(after: 13, subtype: 1) == nil && KeyFocus.beliefs(after: 10, subtype: nil) == nil)

      let lent = AppFocus(pid: 43, isActive: false, watching: false, send: send)
      sent = []
      try lent.enforce(window: nil, point: nil)
      report.equal("without a window the notice names none and carries no modifier", sent, ["13/1/w0"])
      sent = []
      try lent.deactivate()
      report.equal("a belief taken back tells the app it stopped being active", sent, ["13/2/w0"])
      sent = []
      try lent.deactivate()
      report.check("it is told that once", sent.isEmpty)
      sent = []
      report.check("and is told it became active again after that", try lent.enforce(window: nil, point: nil))

      let front = AppFocus(pid: 44, isActive: true, watching: false, send: send)
      sent = []
      try front.enforce(window: nil, point: nil)
      report.equal("an app that is really in front, which the window server has not said has the keyboard, is told the keyboard is its", sent, ["21/-32768/w0"])
      sent = []
      try front.deactivate()
      report.check("an app that is really in front is not told it stopped being active", sent.isEmpty)

      // Popup menu dismissal suppression
      let popup = AppFocus(pid: 46, isActive: false, watching: false, send: send)
      popup.suppressMenuDismissal(for: 5.0)
      report.check("suppressMenuDismissal activates suppression on background app", popup.isMenuDismissalSuppressed)
      sent = []
      _ = try popup.enforce(window: window, point: CGPoint(x: 30, y: 10))
      report.equal("enforce skips extra activation click while menu dismissal is suppressed", sent, ["13/1/w7"])
      sent = []
      try popup.deactivate()
      report.check("non-forced deactivate is skipped while menu dismissal is suppressed", sent.isEmpty && popup.believesActive)
      sent = []
      try popup.deactivate(force: true)
      report.check("forced deactivate clears suppression and deactivates", sent == ["13/2/w0"] && !popup.isMenuDismissalSuppressed && !popup.believesActive)
      front.suppressMenuDismissal(for: 5.0)
      report.check("suppressMenuDismissal does not activate on already-frontmost app", !front.isMenuDismissalSuppressed)
    } catch {
      report.check("the belief is told without an error", false)
    }
  }

  static func sessionAndApproval(_ report: inout Report) {
    // SessionGuard: beginAction -> abortNow -> userStoppedSession -> clearIntervention/stop
    let guardInst = SessionGuard.shared
    defer { guardInst.stop() }
    guardInst.stop()
    var tapFreeUi = UiConfig()
    tapFreeUi.escToAbort = false
    tapFreeUi.detectUserIntervention = false
    do {
      try guardInst.beginAction(pid: 77777, foreground: false, config: tapFreeUi)
      try guardInst.check(pid: 77777)
      report.check("SessionGuard beginAction + check succeeds before abort", true)
    } catch {
      report.check("SessionGuard beginAction + check succeeds before abort", false)
    }
    guardInst.abortNow()
    do {
      try guardInst.check(pid: 77777)
      report.check("SessionGuard abortNow causes check to throw userStoppedSession", false)
    } catch {
      report.equal("SessionGuard abortNow causes check to throw userStoppedSession", (error as? FreeSkyError)?.code, "userStoppedSession")
    }
    guardInst.clearIntervention(for: 77777)
    guardInst.endAction()
    do {
      try guardInst.beginAction(pid: 77777, foreground: false, config: tapFreeUi)
      try guardInst.check(pid: 77777)
      report.check("SessionGuard resets cleanly on next beginAction", true)
    } catch {
      report.check("SessionGuard resets cleanly on next beginAction", false)
    }
    guardInst.stop()

    // AppApproval: approval == "none", "prompt" headless, and "approved" bypass
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("freesky-approval-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let paths = Paths(root: scratch, configFile: scratch.appendingPathComponent("config.json"))
    AppApproval.clearSession()

    var cfgNone = AppConfig()
    cfgNone.apps.approval = "none"
    report.check("AppApproval passes when approval is none", (try? AppApproval.check(bundleId: "com.example.App", appName: "App", config: cfgNone, paths: paths)) != nil)

    var cfgPrompt = AppConfig()
    cfgPrompt.apps.approval = "prompt"
    do {
      try AppApproval.check(bundleId: "com.example.Unapproved", appName: "Unapproved", config: cfgPrompt, paths: paths)
      report.check("AppApproval prompt in headless mode throws appApprovalDenied", false)
    } catch {
      report.equal("AppApproval prompt in headless mode throws appApprovalDenied", (error as? FreeSkyError)?.code, "appApprovalDenied")
    }

    cfgPrompt.apps.approved = ["com.example.Approved", "com.trusted.*"]
    report.check("AppApproval bypasses prompt for exact approved bundleId", (try? AppApproval.check(bundleId: "com.example.Approved", appName: "Approved", config: cfgPrompt, paths: paths)) != nil)
    report.check("AppApproval bypasses prompt for wildcard approved bundleId", (try? AppApproval.check(bundleId: "com.trusted.Tool", appName: "Tool", config: cfgPrompt, paths: paths)) != nil)
  }

  /// Whether what the window server tells an app about the keyboard reaches it, as Codex's
  /// `SystemFocusStealPreventer` decides. 9 is the app the user is in, 42 and 7 the apps FreeSky works
  /// in, 5 FreeSky itself, 600 a background process.
  static func keyFocus(_ report: inout Report) {
    let taken = KeyFocus.Notice(to: 9, about: 42, kind: .taken)
    let returned = KeyFocus.Notice(to: 9, about: 0, kind: .returned)
    var held = KeyFocus.Held(focus: 9)
    func told(_ thief: pid_t, focus: pid_t?, protected: [pid_t], background: Bool = false) -> Bool {
      KeyFocus.tellsTaken(about: thief, focus: focus, protected: protected, background: background)
    }
    report.check("the app that lost the keyboard is told so when the one that took it is none FreeSky works in", told(8, focus: 9, protected: [42]))
    report.check("and not when it is one FreeSky works in", !told(42, focus: 9, protected: [42]))
    report.check("but when it had the keyboard already, or is a background process", told(42, focus: 42, protected: [42]) && told(42, focus: 9, protected: [42], background: true))
    report.check("a takeover from the background is held back: the notice does not pass", !KeyFocus.passing(taken, held: &held, protected: [42], background: false))
    report.equal("and the app that took the keyboard and the one it was taken from are noted", held, KeyFocus.Held(focus: 9, thief: 42, victim: 9))
    report.check("a key of the user's meant for the app that took the keyboard goes to the app it was taken from", KeyFocus.redirected(target: 42, source: 1, own: 5, held: held) == 9)
    report.check("one FreeSky posted, or one meant for another app, is left alone", KeyFocus.redirected(target: 42, source: 5, own: 5, held: held) == nil && KeyFocus.redirected(target: 8, source: 1, own: 5, held: held) == nil)
    report.check("the app that lost the keyboard is not told it came back", !KeyFocus.passing(returned, held: &held, protected: [42], background: false))
    report.check("and is told the next time", KeyFocus.passing(returned, held: &held, protected: [42], background: false))
    report.check("another app is always told", KeyFocus.passing(KeyFocus.Notice(to: 8, about: 0, kind: .returned), held: &held, protected: [42], background: false))
    held = KeyFocus.Held(focus: 9, thief: 42, victim: 9)
    report.check("a takeover by any other app is not held back", KeyFocus.passing(KeyFocus.Notice(to: 9, about: 8, kind: .taken), held: &held, protected: [42], background: false))
    report.check("and ends what was held back", held.thief == nil && held.victim == nil)
    held = KeyFocus.Held(focus: 42, thief: 42, victim: 9, thiefNamed: true)
    report.check("nor one by an app FreeSky works in that is the one the window server last said has the keyboard", KeyFocus.passing(KeyFocus.Notice(to: 8, about: 42, kind: .taken), held: &held, protected: [42], background: false) && held.thief == nil)
    held = KeyFocus.Held(focus: 9, thief: 42, victim: 9)
    report.check("nor one by a background process", KeyFocus.passing(KeyFocus.Notice(to: 9, about: 600, kind: .taken), held: &held, protected: [600], background: true) && held.thief == nil)
    held = KeyFocus.Held(focus: 9)
    report.check("whoever lost the keyboard, a takeover by an app FreeSky works in is held back", !KeyFocus.passing(KeyFocus.Notice(to: 8, about: 42, kind: .taken), held: &held, protected: [42], background: false) && held == KeyFocus.Held(focus: 9, thief: 42, victim: 8))

    var tracked = KeyFocus.Held(focus: 9)
    var learnt: [KeyFocus.Change] = []
    _ = KeyFocus.learning(42, held: &tracked, protected: [42, 7], changes: &learnt)
    report.equal("a notice says which app FreeSky works in got the keyboard", learnt, [KeyFocus.Change(pid: 42, gained: true)])
    learnt = []
    _ = KeyFocus.learning(7, held: &tracked, protected: [42, 7], changes: &learnt)
    report.equal("and then which lost it and which got it", learnt, [KeyFocus.Change(pid: 42, gained: false), KeyFocus.Change(pid: 7, gained: true)])
    tracked = KeyFocus.Held(focus: 9, thief: 42, victim: 9)
    learnt = []
    let handsBack = KeyFocus.learning(42, held: &tracked, protected: [42], changes: &learnt)
    report.check("an app is not said to have got the keyboard by the takeover that is held back", learnt.isEmpty)
    report.check("the first notice that says the app that took it has it hands the keyboard back, the next does not", handsBack && tracked.thiefNamed && !KeyFocus.learning(42, held: &tracked, protected: [42], changes: &learnt))
    report.check("one that says the app it was taken from has it leaves what is held back", { _ = KeyFocus.learning(9, held: &tracked, protected: [42], changes: &learnt); return tracked.thief == 42 && tracked.victim == 9 }())
    report.check("one that names neither ends it", { _ = KeyFocus.learning(11, held: &tracked, protected: [42], changes: &learnt); return tracked.thief == nil && tracked.focus == 11 }())
    tracked = KeyFocus.Held(focus: 9, thief: 42, victim: 9)
    learnt = []
    _ = KeyFocus.learning(42, held: &tracked, protected: [42], changes: &learnt)
    report.check("as in Codex, what is held back stays when the app that took the keyboard is the one named: a key meant for it still goes to the app it was taken from", tracked.thief == 42 && KeyFocus.redirected(target: 42, source: 1, own: 5, held: tracked) == 9)
    tracked = KeyFocus.Held(focus: 9, thief: 42, victim: 9, returnedHeld: true)
    learnt = []
    _ = KeyFocus.learning(42, held: &tracked, protected: [42], changes: &learnt)
    report.equal("once the app it was taken from was told the keyboard came back, the app that took it is told too", learnt, [KeyFocus.Change(pid: 42, gained: true)])

    // What the window server sent at 20:24:59 on 2026-12-05, when the notification center took the
    // keyboard from the app in front and the user then went to the app the notice was about.
    var live = KeyFocus.Held(focus: 50533)
    learnt = []
    let center = KeyFocus.passing(KeyFocus.Notice(to: 50533, about: 682, kind: .taken), held: &live, protected: [50533, 16947], background: true)
    _ = KeyFocus.learning(682, held: &live, protected: [50533, 16947], changes: &learnt)
    _ = KeyFocus.learning(16947, held: &live, protected: [50533, 16947], changes: &learnt)
    let chat = KeyFocus.passing(KeyFocus.Notice(to: 16947, about: 16947, kind: .returned), held: &live, protected: [50533, 16947], background: false)
    report.check("a takeover by the notification center is not held back", center && live.thief == nil)
    report.equal("the app the user went to is said to have got the keyboard, the one in front to have lost it", learnt, [KeyFocus.Change(pid: 50533, gained: false), KeyFocus.Change(pid: 16947, gained: true)])
    report.check("and is told the keyboard is its own", chat && live.focus == 16947)

    do {
      let returnedEvent = try SynthesizedEvent.keyFocusReturned()
      report.equal("a notice is read from its fields", KeyFocus.read(returnedEvent), KeyFocus.Notice(to: 0, about: 0, kind: .returned))
      let takenEvent = NSEvent.otherEvent(
        with: NSEvent.EventType(rawValue: 21)!, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        subtype: 0x4000, data1: 0, data2: 0
      )!.cgEvent!
      takenEvent.setIntegerValueField(SynthesizedEvent.field(40), value: 9)
      takenEvent.setIntegerValueField(SynthesizedEvent.field(73), value: 42)
      report.equal("with who it is for and who it is about", KeyFocus.read(takenEvent), taken)
      let appAct = try SynthesizedEvent.appActivated(window: nil)
      report.check("a non-key-focus notice with about == 0 returns nil", KeyFocus.read(appAct) == nil)
      let otherEvent = NSEvent.otherEvent(
        with: NSEvent.EventType(rawValue: 21)!, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        subtype: 1, data1: 0, data2: 0
      )!.cgEvent!
      otherEvent.setIntegerValueField(SynthesizedEvent.field(73), value: 42)
      report.equal("a non-key-focus notice naming a process is of the other kind", KeyFocus.read(otherEvent)?.kind, .other)
    } catch {
      report.check("the notices are made without an error", false)
    }

    // UUID-scoped FocusStealPreventer tokens: unregistering one token for a PID must not remove another.
    let token1 = FocusStealPreventer.shared.startPreventingFocusStealing(for: 99991, targetLostFocusHandler: {}, targetGainedFocusHandler: {})
    let token2 = FocusStealPreventer.shared.startPreventingFocusStealing(for: 99991, targetLostFocusHandler: {}, targetGainedFocusHandler: {})
    FocusStealPreventer.shared.stopPreventingFocusStealing(token: token1)
    report.check("stopping one registration token leaves the second active", FocusStealPreventer.shared.hasActiveTaps)
    FocusStealPreventer.shared.stopPreventingFocusStealing(token: token2)
    report.check("stopping the last registration token tears down all taps", !FocusStealPreventer.shared.hasActiveTaps)
  }

  /// Whether the app that was in front is put back after a click FreeSky sent to another process made the
  /// app come to the front: only when the user touched nothing in the meantime.
  static func frontRestore(_ report: inout Report) {
    report.check("the user touched nothing: the second reading is the first and the time that passed", Input.untouched(idleBefore: 4, idleAfter: 4.3, elapsed: 0.3))
    report.check("and something when they touched the keyboard or the pointer meanwhile", !Input.untouched(idleBefore: 4, idleAfter: 0.1, elapsed: 0.3))
    report.check("nothing is assumed when the system does not say", !Input.untouched(idleBefore: nil, idleAfter: 3, elapsed: 0.3) && !Input.untouched(idleBefore: 3, idleAfter: nil, elapsed: 0.3))
    report.check("the readings are taken a moment apart, so a little slack is left", Input.untouched(idleBefore: 1, idleAfter: 1.29, elapsed: 0.3))
  }

  /// Where the pointer events of an action at a point go, as Codex's `target(forMouseEventAt:)` decides.
  /// 42 is the app, 500 its window at the point, 7 a process that serves content in that window, 9 the
  /// app the user is in.
  static func pointerTarget(_ report: inout Report) {
    let own = Pointer.Target(pid: 42, window: 500)
    let served = Pointer.Target(pid: 7, window: 500)
    func facts(
      window: Pointer.Target? = own, element: Bool = true, served: Pointer.Target? = nil, wideElement: Bool = false, wideServed: Pointer.Target? = nil,
      frontmost: Bool = true, safari: Bool = false
    ) -> Pointer.Facts {
      Pointer.Facts(app: 42, safari: safari, window: window, element: element, served: served, wideElement: wideElement, wideServed: wideServed, frontmost: frontmost)
    }
    func decided(_ facts: Pointer.Facts) -> Result<Pointer.Target, Pointer.Miss> {
      do { return .success(try Pointer.target(facts)) } catch let miss as Pointer.Miss { return .failure(miss) } catch { return .failure(.nothing) }
    }
    report.equal("the app's own window, in front, with nothing of another process there", decided(facts(wideElement: true)), .success(own))
    report.equal("the same window with an AX element at the point, even when occluded behind another window", decided(facts(frontmost: false)), .success(own))
    report.equal("content the app's tree shows as served by another process", decided(facts(served: served)), .success(served))
    report.equal("even where another window is drawn over it", decided(facts(served: served, frontmost: false)), .success(served))
    report.equal("no element at the point and another window over it", decided(facts(element: false, frontmost: false)), .failure(.covered))
    report.equal("no element at the point, and in front: the whole screen says it is the app's", decided(facts(element: false, wideElement: true)), .success(own))
    report.equal("Safari's content is its own wherever the window is", decided(facts(element: false, frontmost: false, safari: true)), .success(own))
    report.equal("a window another process serves goes to that process", decided(facts(window: Pointer.Target(pid: 9, window: 500), frontmost: false)), .success(Pointer.Target(pid: 9, window: 500)))
    report.equal("in front, the whole screen decides over the app's tree", decided(facts(served: served, wideElement: true)), .success(own))
    report.equal("and names the other process when it is served by one", decided(facts(wideElement: true, wideServed: served)), .success(served))
    report.equal("no window of the app at the point", decided(facts(window: nil)), .failure(.outside))
    let sheet = CGRect(x: 255, y: 700, width: 370, height: 182)
    report.equal(
      "events for content another process serves name that process's window of the hosting window's bounds",
      Pointer.window(for: served, hostedIn: sheet, owned: [(id: 14886, frame: CGRect(x: 0, y: 580, width: 500, height: 500)), (id: 14885, frame: sheet)]), 14885
    )
    report.equal(
      "Pointer.window tolerates small frame rounding differences",
      Pointer.window(for: served, hostedIn: sheet, owned: [(id: 14887, frame: CGRect(x: 256, y: 701, width: 369, height: 181))]), 14887
    )
    report.equal(
      "Pointer.window falls back to high-overlap owned window",
      Pointer.window(for: served, hostedIn: sheet, owned: [(id: 14888, frame: CGRect(x: 260, y: 710, width: 350, height: 165))]), 14888
    )
    report.equal("and the hosting window when that process has none of these bounds", Pointer.window(for: served, hostedIn: sheet, owned: [(id: 14885, frame: .zero)]), served.window)
    report.equal("in front with an AX element at the point targets own window even without wideElement", decided(facts()), .success(own))
    report.equal("in front with no AX element and nothing on the whole screen at the point", decided(facts(element: false, wideElement: false)), .failure(.nothing))
    report.equal("where another process serves the window, that does not matter", decided(facts(window: Pointer.Target(pid: 9, window: 500))), .success(Pointer.Target(pid: 9, window: 500)))
  }

  static func codexOverlayAndHelpers(_ report: inout Report) {
    // Apps.windowLayer / Apps.isWindowOnActiveSpace safe behavior.
    report.equal("Apps.windowLayer returns 0 for window 0", Apps.windowLayer(of: 0), 0)
    report.equal("Apps.isWindowOnActiveSpace returns false for window 0", Apps.isWindowOnActiveSpace(0), false)
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
       let sample = list.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0 != 0 }),
       let wid = (sample[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
       let expectedLayer = (sample[kCGWindowLayer as String] as? NSNumber)?.intValue
    {
      report.check("Apps.isWindowOnActiveSpace returns true for an on-screen window", Apps.isWindowOnActiveSpace(wid))
      report.equal("Apps.windowLayer matches kCGWindowLayer of an on-screen window", Apps.windowLayer(of: wid), expectedLayer)
    }

    // ControlOverlay: headless calls are safe no-ops and never create any .floating (layer 3) windows.
    let hadNSApp = (NSApp != nil)
    ControlOverlay.shared.showCursorAction(at: CGPoint(x: 120, y: 120), kind: "click", targetWindowId: nil)
    ControlOverlay.shared.showCursorAction(at: CGPoint(x: 120, y: 120), kind: "click", targetWindowId: 0)
    ControlOverlay.shared.showCursorAction(at: CGPoint(x: 120, y: 120), kind: "type", targetWindowId: 12345, targetWindowLayer: 0)
    ControlOverlay.shared.scheduleAutoHide(after: 0.1)
    ControlOverlay.shared.hide()
    report.check("ControlOverlay does not initialize NSApp when headless", hadNSApp || NSApp == nil)
    let ownPid = getpid()
    let floatingWindows = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).filter { info in
      (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownPid
        && (info[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.floatingWindow))
    }
    report.equal("ControlOverlay creates zero .floating windows", floatingWindows.count, 0)

    // McpServer.stateContent prepends <app_specific_instructions> and strips app_instructions from JSON header.
    let withInstr = McpServer.stateContent([
      "app": "com.apple.Safari",
      "text": "0 window Safari",
      "app_instructions": "Safari: Use super+l to navigate.",
    ])
    let firstText = withInstr.first?["text"] as? String ?? ""
    let secondHeader = withInstr.count > 1 ? (withInstr[1]["text"] as? String ?? "") : ""
    let thirdTree = withInstr.count > 2 ? (withInstr[2]["text"] as? String ?? "") : ""
    report.check(
      "McpServer.stateContent prepends <app_specific_instructions> block",
      firstText == "<app_specific_instructions>\nSafari: Use super+l to navigate.\n</app_specific_instructions>"
    )
    report.check(
      "McpServer.stateContent removes app_instructions from JSON header and keeps tree",
      !secondHeader.contains("app_instructions") && secondHeader.contains("com.apple.Safari") && thirdTree == "0 window Safari"
    )
    let withoutInstr = McpServer.stateContent(["app": "io.freesky.demo", "text": "0 window Demo"])
    report.check(
      "McpServer.stateContent omits <app_specific_instructions> when absent",
      withoutInstr.count == 2 && !(withoutInstr[0]["text"] as? String ?? "").contains("<app_specific_instructions>")
    )
  }

  /// What follows telling an app it is in front, before the click that needs it: `AppFocus.settle`.
  /// The clock and what the system answers are written here; what was asked and done is read back.
  static func settling(_ report: inout Report) async {
    report.check("a gesture beginning or ending is something going on", Settle.inFlux(19, subtype: nil) && Settle.inFlux(20, subtype: nil))
    report.check("a notice of a window that stopped looking key or main is not", !Settle.inFlux(13, subtype: 22) && !Settle.inFlux(13, subtype: 23))
    report.check("any other notice is, and one whose subtype was not read", Settle.inFlux(13, subtype: 4) && Settle.inFlux(13, subtype: nil))
    report.check("a key is not a notice", !Settle.inFlux(10, subtype: nil))
    let user: CGWindowID = 50
    let screen: [(number: CGWindowID, pid: pid_t, layer: Int)] = [(51, 9, 0), (52, 42, 3), (user, 9, 0), (53, 42, 0), (54, 7, 0)]
    report.check("a window of the app over the user's window at the same level covers it", Settle.covered([(60, 42, 0), (user, 9, 0)], user: user, by: 42))
    report.check("one floating above everything, or behind the user's window, does not", !Settle.covered(screen, user: user, by: 42))
    report.check("a window of another app over the user's window does not", !Settle.covered(screen, user: 53, by: 42))
    report.check("a user's window that is not on screen covers nothing", !Settle.covered([], user: user, by: 42))

    final class World {
      var time = 0.0
      var front: pid_t? = 9
      /// When the app starts saying it is in front; nil when it does not say.
      var saysAt: Double? = 0.03
      var notices: [Double] = []
      /// A notice arriving with every look, as when the user keeps switching apps.
      var alwaysNoticed = false
      var covered = false
      var changesFrontAt: (time: Double, pid: pid_t)?
      var putBackFails = false
      var raised = 0, putBack: [pid_t] = [], watches = 0, stops = 0, pauses = 0
    }
    func surroundings(_ w: World, error: AXError? = nil) -> AppFocus.Surroundings {
      AppFocus.Surroundings(
        now: { w.time },
        frontmost: { w.front },
        believes: {
          if let error { throw SettleFailure.unreadable(error) }
          return w.saysAt.map { w.time >= $0 }
        },
        pause: {
          w.pauses += 1
          w.time += Settle.Timing.step
          if let change = w.changesFrontAt, w.time >= change.time {
            w.front = change.pid
            w.changesFrontAt = nil
          }
        },
        watch: {
          w.watches += 1
          return Watching { w.stops += 1 }
        },
        activity: { w.alwaysNoticed ? w.time : w.notices.last },
        forgetActivity: { w.notices = [] },
        userWindow: { _ in (covered: { w.covered }, raise: { w.raised += 1 }) },
        putFrontBack: { owner in
          w.putBack.append(owner)
          if w.putBackFails { return false }
          w.front = owner
          return true
        }
      )
    }
    let focus = AppFocus(pid: 42, isActive: false, watching: false, send: { _, _ in })
    func outcome(_ w: World, error: AXError? = nil) async -> String {
      do {
        return try await focus.settle(surroundings(w, error: error)) ? "raised" : "settled"
      } catch let failure as SettleFailure {
        switch failure {
        case .notQuiet: return "notQuiet"
        case .frontChanged(let pid): return "frontChanged(\(pid.map(String.init) ?? "nil"))"
        case .notRestored(let pid): return "notRestored(\(pid))"
        case .unreadable(let error): return "unreadable(\(error.rawValue))"
        }
      } catch {
        return "another error: \(error)"
      }
    }
    // An app that was in front already stays there and has the keyboard; the app told it is in front is 42.
    let quiet = World()
    report.equal("the click follows once the app says it is in front", await outcome(quiet), "settled")
    report.equal("which is three looks later here", quiet.pauses, 3)
    report.equal("the front app and this app were watched meanwhile, and are not any more", quiet.watches * 100 + quiet.stops, 101)
    report.check("nothing is put back while nothing moved", quiet.raised == 0 && quiet.putBack.isEmpty && !quiet.covered)
    let unknown = World()
    unknown.saysAt = nil
    let unknownOutcome = await outcome(unknown)
    report.check("an app that does not say whether it is in front is not waited for", unknownOutcome == "settled" && unknown.pauses == 0)
    let slow = World()
    slow.saysAt = 5
    let slowOutcome = await outcome(slow)
    report.check("an app that has not taken it after a second is not waited for longer", slowOutcome == "settled" && abs(slow.time - 1.0) < 1e-6)
    let noticed = World()
    noticed.notices = [0.02]
    let noticedOutcome = await outcome(noticed)
    report.check("after a notice the front app is left alone for a tenth of a second", noticedOutcome == "settled" && noticed.time >= 0.119 && noticed.time < 0.131)
    let busy = World()
    busy.alwaysNoticed = true
    report.equal("notices that do not end stop it at two seconds, with no click", await outcome(busy), "notQuiet")
    report.check("having looked the whole two seconds", busy.time >= 2.0 - 1e-6 && busy.stops == 1)
    let moved = World()
    moved.covered = true
    report.equal("a window of the app over the user's window has it put back in front", await outcome(moved), "raised")
    report.equal("once", moved.raised, 1)
    let other = World()
    other.changesFrontAt = (0.02, 11)
    let stayed = World()
    stayed.front = 11
    stayed.saysAt = 0
    report.check("an app that was in front already is the one the user is in", await outcome(stayed) == "settled" && other.front == 9)
    report.equal("another app coming to the front stops it, with no click", await outcome(other), "frontChanged(11)")
    let taken = World()
    taken.changesFrontAt = (0.02, 42)
    let takenOutcome = await outcome(taken)
    report.check("the app coming to the front for real has the front given back to the app that had it", takenOutcome == "settled" && taken.putBack == [9])
    let stuck = World()
    stuck.changesFrontAt = (0.02, 42)
    stuck.putBackFails = true
    report.equal("when that cannot be done it stops, with no click", await outcome(stuck), "notRestored(9)")
    let own = World()
    own.front = 42
    own.saysAt = 0
    let ownOutcome = await outcome(own)
    report.check("an app that was in front already is not put anywhere", ownOutcome == "settled" && own.putBack.isEmpty && own.pauses == 0)
    report.equal("an app that does not answer when asked is an error", await outcome(World(), error: .cannotComplete), "unreadable(-25204)")
    report.equal("nothing is drawn off screen", Apps.ownerOfHit(at: CGPoint(x: -100_000, y: -100_000)) == nil, true)
    let app = NSRunningApplication(processIdentifier: getpid())
    let reasons: [(SettleFailure, String)] = [(.notQuiet, "not_quiet"), (.frontChanged(pid: 11), "front_changed"), (.notRestored(pid: 9), "front_not_restored"), (.unreadable(.failure), "ax_error")]
    for (failure, reason) in reasons {
      let error = Input.unsettled(failure, app: app)
      report.equal("a click not sent is reported as \(reason)", error.code == "focusNotSettled" && (error.details?["reason"] as? String) == reason && error.message.contains("Nothing was sent"), true)
    }
  }

  static func snapshot(_ report: inout Report) {
    var snapshot = Snapshot(
      app: "Demo", bundleIdentifier: "io.freesky.fixture", pid: 42, windowId: 7,
      windowFrame: Rect(CGRect(x: 100, y: 50, width: 400, height: 300))
    )
    snapshot.screenshot = ScreenshotRecord(path: "/tmp/a.png", url: "file:///tmp/a.png", width: 800, height: 600, pointsPerPixel: 0.5, pointsPerPixelY: 0.25)
    snapshot.elements = [
      SnapshotElement(index: 3, path: [0, 1], role: "button", identifier: nil, title: "OK", description: "Confirm", help: nil, frame: Rect(CGRect(x: 1, y: 2, width: 10, height: 5)), actions: ["AXPress"]),
    ]
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freesky-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = SnapshotStore(directory: directory)
    let key = SnapshotStore.key(bundleIdentifier: "io.freesky.fixture", pid: 42)
    var loaded: Snapshot?
    do {
      try store.save(snapshot, key: key)
      loaded = store.load(key)
    } catch {
      report.failures.append("snapshot save: \(error)")
    }
    report.equal("snapshot round trip keeps paths", loaded?.elements.first?.path, [0, 1])
    report.equal("snapshot round trip keeps signatures", loaded?.elements.first?.signature, snapshot.elements[0].signature)
    report.equal("snapshot round trip keeps descriptions", loaded?.elements.first?.description, "Confirm")
    let cancelBtn = node("button", description: "Cancel"), deleteBtn = node("button", description: "Delete")
    report.check("Ax.signature differentiates icon buttons by description", Ax.signature(cancelBtn) != Ax.signature(deleteBtn))
    report.equal("snapshot round trip keeps frames", loaded?.elements.first?.frame?.width, 10.0)
    report.equal("screenshot coordinates use independent X/Y scale", snapshot.screenPoint(x: 10, y: 20), CGPoint(x: 105, y: 55))
    report.equal("screenshot coordinates respect live windowFrame override", snapshot.screenPoint(x: 10, y: 20, windowFrame: Rect(CGRect(x: 200, y: 80, width: 400, height: 300))), CGPoint(x: 205, y: 85))
    report.equal("without a screenshot coordinates are points", Snapshot(app: "a", bundleIdentifier: nil, pid: 1, windowId: 1, windowFrame: Rect(CGRect(x: 100, y: 50, width: 400, height: 300))).screenPoint(x: 10, y: 20), CGPoint(x: 110, y: 70))
    // Where the pointer goes for an element: the middle of the part that shows, inside the scroll
    // area it is in and the window. The window here is x 100…500, y 50…350, the scroll area y 250…330.
    var scrolled = Snapshot(app: "Demo", bundleIdentifier: nil, pid: 42, windowId: 7, windowFrame: Rect(CGRect(x: 100, y: 50, width: 400, height: 300)))
    scrolled.elements = [
      SnapshotElement(index: 0, path: [0, 0], role: "scrollarea", identifier: nil, title: nil, help: nil, frame: Rect(CGRect(x: 100, y: 250, width: 300, height: 80)), actions: []),
    ]
    func log(at y: CGFloat) -> AxNode {
      var node = AxNode()
      node.role = "textarea"
      node.path = [0, 0, 0]
      node.frame = CGRect(x: 100, y: y, width: 280, height: 840)
      return node
    }
    func middle(of node: AxNode) -> CGPoint? { scrolled.shownPart(of: node).map { CGPoint(x: $0.midX, y: $0.midY) } }
    report.equal("a log is pointed at where it shows", middle(of: log(at: 250)), CGPoint(x: 240, y: 290))
    // Scrolled, the log's own centre is above the scroll area, among other controls.
    report.equal("a scrolled log is pointed at where it shows", middle(of: log(at: 60)), CGPoint(x: 240, y: 290))
    report.equal("a log scrolled out of its scroll area shows nowhere", middle(of: log(at: -900)), nil)
    var outside = AxNode()
    outside.path = [0, 1]
    outside.frame = CGRect(x: 100, y: 300, width: 100, height: 200)
    report.equal("the part of an element outside the window is left out", middle(of: outside), CGPoint(x: 150, y: 325))
    outside.frame = CGRect(x: 600, y: 50, width: 50, height: 50)
    report.equal("an element outside the window frame is pointed at where it is", middle(of: outside), CGPoint(x: 625, y: 75))
    report.equal("snapshot keys are file names", SnapshotStore.key(bundleIdentifier: "io.freesky.fixture", pid: 42), "snapshot-io.freesky.fixture")
    report.equal("apps without an identifier key by pid", SnapshotStore.key(bundleIdentifier: nil, pid: 42), "snapshot-pid-42")
  }
}
