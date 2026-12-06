import CoreGraphics
import Foundation

/// Checks that need no permissions: `freesky selftest`.
@MainActor
enum SelfTest {
  struct Report {
    var checks = 0
    var failures: [String] = []

    mutating func check(_ name: String, _ condition: Bool) {
      checks += 1
      if !condition { failures.append(name) }
    }

    mutating func equal<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
      checks += 1
      if actual != expected { failures.append("\(name): expected \(expected), got \(actual)") }
    }
  }

  static func run() async -> [String: Any] {
    var report = Report()
    roles(&report)
    pruning(&report)
    urlShortening(&report)
    extrasRendering(&report)
    textDiff(&report)
    budget(&report)
    optionParsing(&report)
    keys(&report)
    posting(&report)
    matching(&report)
    callers(&report)
    configuration(&report)
    snapshot(&report)
    focus(&report)
    sessionAndApproval(&report)
    keyFocus(&report)
    pointerTarget(&report)
    frontRestore(&report)
    codexOverlayAndHelpers(&report)
    await settling(&report)
    await routing(&report)
    await mcp(&report)
    return ["ok": report.failures.isEmpty, "checks": report.checks, "failures": report.failures]
  }

  /// When work moves to the detached instance: only a grant this process actually lacked sends it there.
  private static func routing(_ report: inout Report) async {
    report.check("a missing grant moves the work", Handoff.needed(for: FreeSkyError("permissionsNotGranted", "x")))
    report.check("headless appApprovalDenied moves the work to GUI app", Handoff.needed(for: FreeSkyError(.appApprovalDenied, "Per-app approval is enabled, but no GUI session is available.")))
    report.check("explicit user appApprovalDenied stays here", !Handoff.needed(for: FreeSkyError(.appApprovalDenied, "User denied Computer Use access.")))
    report.check("any other failure stays here", !Handoff.needed(for: FreeSkyError("actionFailed", "x")) && !Handoff.needed(for: FreeSkyError("invalidArgument", "x")))
    report.check("a result that warns about a grant moves the work", Handoff.needed(forWarnings: [["code": "captureFailed"], ["code": "permissionsNotGranted"]]))
    report.check("other warnings stay here", !Handoff.needed(forWarnings: [["code": "captureFailed"]]) && !Handoff.needed(forWarnings: nil))

    func toolResult(_ value: Any, isError: Bool) -> [String: Any] {
      ["result": ["isError": isError, "content": [["type": "text", "text": String(decoding: Json.render(value), as: UTF8.self)]]]]
    }
    report.check("a tool error about a grant moves the work", Handoff.needed(forResponse: toolResult(FreeSkyError("permissionsNotGranted", "x").json, isError: true)))
    report.check("a tool error about arguments stays here", !Handoff.needed(forResponse: toolResult(FreeSkyError("invalidArgument", "x").json, isError: true)))
    report.check("an observation that warns about a grant moves the work", Handoff.needed(forResponse: toolResult(["app": "x", "warnings": [["code": "permissionsNotGranted"]]], isError: false)))
    report.check("a complete observation stays here", !Handoff.needed(forResponse: toolResult(["app": "x", "warnings": []], isError: false)))
    report.check("a plain answer stays here", !Handoff.needed(forResponse: ["result": ["content": [["type": "text", "text": "ok"]]]]) && !Handoff.needed(forResponse: nil))

    // What a freesky does with one request; the decision is forced here because a granted test machine would keep the work.
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("freesky-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let paths = Paths(root: scratch, configFile: scratch.appendingPathComponent("config.json"))
    var config = AppConfig()
    config.callers.mode = "open"
    let call = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"click","arguments":{"app":"x"}}}"#
    var relayed: [[String: Any]] = []
    let relay: McpServer.Relay = { request in
      relayed.append(request)
      return ["jsonrpc": "2.0", "id": request["id"] ?? NSNull(), "result": ["content": [["type": "text", "text": "relayed"]]]]
    }
    func isError(_ response: [String: Any]?) -> Bool { (response?["result"] as? [String: Any])?["isError"] as? Bool == true }
    func text(_ response: [String: Any]?) -> String {
      ((response?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    }

    let moved = await McpServer.route(line: call, config: config, paths: paths, relay: relay, handoff: { _ in true })
    report.check("moved work is relayed and the relay's answer is returned", relayed.count == 1 && moved?["id"] as? Int == 7 && !isError(moved))
    relayed = []
    let kept = await McpServer.route(line: call, config: config, paths: paths, relay: relay, handoff: { _ in false })
    // Answered here with whatever stops the click: there is no such app, or the screen is locked.
    let why = text(kept)
    report.check("work that is not moved is answered here", relayed.isEmpty && isError(kept) && (why.contains("invalidApp") || why.contains("screenLocked")))
    relayed = []
    var closed = AppConfig()
    closed.callers.mode = "allowlist"
    let refused = await McpServer.route(line: call, config: closed, paths: paths, relay: relay, handoff: { _ in true })
    report.check("an unlisted caller is refused before anything is relayed", isError(refused) && relayed.isEmpty && text(refused).contains("callerNotAllowed"))
    let gone: McpServer.Relay = { _ in throw FreeSkyError("workerUnavailable", "gone") }
    let failed = await McpServer.route(line: call, config: config, paths: paths, relay: gone, handoff: { _ in true })
    report.check("a relay that fails becomes a tool error", isError(failed) && text(failed).contains("workerUnavailable"))
    // With the real decision: an error that is not about a grant never moves.
    relayed = []
    let unknown = await McpServer.route(line: #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"nope"}}"#, config: config, paths: paths, relay: relay)
    report.check("an unknown tool is an error even when work would move", relayed.isEmpty && (unknown?["error"] as? [String: Any])?["code"] as? Int == -32602)

    let error = FreeSkyError("actionFailed", "nope", details: ["index": 3])
    let restored = FreeSkyError(json: error.json)
    report.check("an error survives the trip through JSON", restored.code == "actionFailed" && restored.message == "nope" && restored.details?["index"] as? Int == 3)
  }

  private static func mcp(_ report: inout Report) async {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("freesky-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let config = AppConfig()
    let paths = Paths(root: scratch, configFile: scratch.appendingPathComponent("config.json"))

    func result(_ response: [String: Any]?) -> [String: Any]? { response?["result"] as? [String: Any] }
    func send(_ id: Int, _ method: String, _ params: [String: Any] = [:]) async -> [String: Any]? {
      var request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
      if !params.isEmpty { request["params"] = params }
      return await McpServer.handle(request: request, config: config, paths: paths)
    }

    let initialize = await send(1, "initialize", ["protocolVersion": "2025-06-18"])
    report.equal("initialize echoes a known protocol", result(initialize)?["protocolVersion"] as? String, "2025-06-18")
    let unknownVersion = await send(1, "initialize", ["protocolVersion": "1999-01-01"])
    report.equal("an unknown protocol falls back to the newest", result(unknownVersion)?["protocolVersion"] as? String, McpServer.protocolVersions.last)
    let tools = result(await send(2, "tools/list"))?["tools"] as? [[String: Any]] ?? []
    report.equal(
      "tools/list exposes the action set",
      tools.compactMap { $0["name"] as? String },
      ["list_apps", "get_app_state", "click", "drag", "scroll", "type_text", "press_key", "paste", "set_value", "select_text", "perform_secondary_action"]
    )
    report.check("every tool declares an object schema", tools.allSatisfy { (($0["inputSchema"] as? [String: Any])?["type"] as? String) == "object" })
    func toolProps(_ name: String) -> [String: Any] {
      let tool = tools.first { ($0["name"] as? String) == name }
      return ((tool?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    }
    report.check("list_apps schema exposes include_installed", toolProps("list_apps")["include_installed"] != nil)
    let stateProps = toolProps("get_app_state")
    report.check("get_app_state schema exposes disable_diff, disableDiff, wait_for_settle", stateProps["disable_diff"] != nil && stateProps["disableDiff"] != nil && stateProps["wait_for_settle"] != nil)
    let clickProps = toolProps("click")
    let clickButtons = ((clickProps["mouse_button"] as? [String: Any])?["enum"] as? [String]) ?? []
    report.check("click schema exposes key, duration, and l/r/m buttons", clickProps["key"] != nil && clickProps["duration"] != nil && clickButtons.contains("l") && clickButtons.contains("r") && clickButtons.contains("m"))
    report.check("press_key schema exposes duration", toolProps("press_key")["duration"] != nil)
    let scrollProps = toolProps("scroll")
    let scrollDirs = ((scrollProps["direction"] as? [String: Any])?["enum"] as? [String]) ?? []
    report.check("scroll schema uses number pages and u/d/l/r directions", ((scrollProps["pages"] as? [String: Any])?["type"] as? String) == "number" && scrollDirs.contains("u") && scrollDirs.contains("d") && scrollDirs.contains("l") && scrollDirs.contains("r"))
    let pasteFormats = ((toolProps("paste")["format"] as? [String: Any])?["enum"] as? [String]) ?? []
    report.check("paste schema accepts md format", pasteFormats.contains("md"))
    report.check("set_value schema exposes submit", toolProps("set_value")["submit"] != nil)
    report.check("notifications get no reply", await McpServer.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, config: config, paths: paths) == nil)
    let broken = await McpServer.handle(line: "{", config: config, paths: paths)
    report.equal("a broken line is a parse error", (broken?["error"] as? [String: Any])?["code"] as? Int, -32700)
    let nonObject = await McpServer.handle(line: "[]", config: config, paths: paths)
    report.equal("a non-object JSON payload is an invalid request", (nonObject?["error"] as? [String: Any])?["code"] as? Int, -32600)
    let badVersion = await McpServer.handle(line: #"{"jsonrpc":"1.0","id":"v1","method":"ping"}"#, config: config, paths: paths)
    report.check("wrong jsonrpc version is -32600 with echoed string id", (badVersion?["error"] as? [String: Any])?["code"] as? Int == -32600 && badVersion?["id"] as? String == "v1")
    let noReplyPing = await McpServer.handle(line: #"{"jsonrpc":"2.0","method":"ping"}"#, config: config, paths: paths)
    report.check("a method without id is a notification and gets no reply", noReplyPing == nil)
    let unknownMethod = await send(20, "no/such_method")
    report.equal("an unknown method is -32601", (unknownMethod?["error"] as? [String: Any])?["code"] as? Int, -32601)
    let unknown = await send(3, "tools/call", ["name": "nope"])
    report.equal("an unknown tool is a JSON-RPC error", (unknown?["error"] as? [String: Any])?["code"] as? Int, -32602)
    let badArgs = await send(21, "tools/call", ["name": "list_apps", "arguments": "bad"])
    report.equal("non-object tool arguments are -32602", (badArgs?["error"] as? [String: Any])?["code"] as? Int, -32602)
    let boolAsInt = result(await send(22, "tools/call", ["name": "click", "arguments": ["app": "x", "element_index": true]]))
    let boolText = ((boolAsInt?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    report.check("boolean passed as integer argument is rejected", boolAsInt?["isError"] as? Bool == true && boolText.contains("invalidArgument"))

    // The default mode is open, so any caller is admitted out of the box.
    let admitted = result(await send(4, "tools/call", ["name": "list_apps"]))
    report.check("default open mode admits list_apps", admitted?["isError"] as? Bool != true)
    let appsText = ((admitted?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    if let appsObj = Json.object(appsText), let listedApps = appsObj["apps"] as? [[String: Any]] {
      report.check("list_apps returns display_name for every app", !listedApps.isEmpty && listedApps.allSatisfy { ($0["display_name"] as? String)?.isEmpty == false })
      let runningFlags = listedApps.map { ($0["is_running"] as? Bool) == true }
      let firstNonRunning = runningFlags.firstIndex(of: false)
      let hasRunningAfterNonRunning = firstNonRunning.map { runningFlags[$0...].contains(true) } ?? false
      report.check("list_apps orders running apps before installed apps", !hasRunningAfterNonRunning)
    } else {
      report.check("list_apps returns valid apps JSON", false)
    }

    // In allowlist mode with an empty allowlist, an unlisted caller is refused and told how to fix it.
    var allowlistConfig = AppConfig()
    allowlistConfig.callers.mode = "allowlist"
    let denied = result(await McpServer.handle(request: ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "list_apps"]], config: allowlistConfig, paths: paths))
    let content = denied?["content"] as? [[String: Any]] ?? []
    let text = content.first?["text"] as? String ?? ""
    report.check("an unlisted caller in allowlist mode gets isError", denied?["isError"] as? Bool == true)
    report.check("the refusal names its code and the next step", text.contains("callerNotAllowed") && (text.contains("freesky callers allow") || text.contains("freesky callers mode open")))
  }
}
