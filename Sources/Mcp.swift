import Foundation

/// One tool as MCP clients see it. A handler returns the tool's content blocks.
struct McpTool {
  let name: String
  let description: String
  let inputSchema: [String: Any]
  let annotations: [String: Any]
  let handler: @MainActor ([String: Any]) async throws -> [[String: Any]]

  var json: [String: Any] {
    ["name": name, "description": description, "inputSchema": inputSchema, "annotations": annotations]
  }
}

/// Arguments of one tool call, read and strictly validated by key.
struct Args {
  let values: [String: Any]

  private static func isBool(_ number: NSNumber) -> Bool {
    CFGetTypeID(number) == CFBooleanGetTypeID()
  }

  func string(_ key: String) throws -> String? {
    try rawString(key).flatMap(nonEmpty)
  }

  func rawString(_ key: String) throws -> String? {
    guard let raw = values[key], !(raw is NSNull) else { return nil }
    guard let value = raw as? String else {
      throw FreeSkyError("invalidArgument", "Argument '\(key)' must be a string.")
    }
    return value
  }

  func int(_ key: String) throws -> Int? {
    guard let raw = values[key], !(raw is NSNull) else { return nil }
    guard let number = raw as? NSNumber, !Self.isBool(number) else {
      throw FreeSkyError("invalidArgument", "Argument '\(key)' must be an integer.")
    }
    let value = number.doubleValue
    guard value.isFinite, value.rounded() == value, abs(value) < 1e15 else {
      throw FreeSkyError("invalidArgument", "Argument '\(key)' must be an integer.")
    }
    return Int(value)
  }

  func double(_ key: String) throws -> Double? {
    guard let raw = values[key], !(raw is NSNull) else { return nil }
    guard let number = raw as? NSNumber, !Self.isBool(number), number.doubleValue.isFinite else {
      throw FreeSkyError("invalidArgument", "Argument '\(key)' must be a finite number.")
    }
    return number.doubleValue
  }

  func bool(_ key: String) throws -> Bool? {
    guard let raw = values[key], !(raw is NSNull) else { return nil }
    guard let number = raw as? NSNumber, Self.isBool(number) else {
      throw FreeSkyError("invalidArgument", "Argument '\(key)' must be a boolean.")
    }
    return number.boolValue
  }
}

/// A Model Context Protocol server over stdio: newline-delimited JSON-RPC 2.0.
/// stdout carries only protocol messages; diagnostics go to stderr.
@MainActor
enum McpServer {
  static let protocolVersions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]

  // MARK: Transport

  static func serve(_ paths: Paths) async -> Int32 {
    let (stream, continuation) = AsyncStream<String>.makeStream()
    DispatchQueue.global(qos: .utility).async {
      while let line = readLine(strippingNewline: true) { continuation.yield(line) }
      continuation.finish()
    }
    for await line in stream {
      guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
      let response: [String: Any]?
      do {
        let config = try AppConfig.load(paths)
        response = await route(line: line, config: config, paths: paths)
      } catch {
        let reported = error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)
        switch parseLine(line) {
        case .request(let req) where req["id"] != nil:
          response = ["jsonrpc": "2.0", "id": req["id"] ?? NSNull(), "error": ["code": -32603, "message": "\(reported.code): \(reported.message)"]]
        case .request:
          response = nil
        case .error(let err):
          response = err
        }
      }
      if let response {
        let payload = Data((String(decoding: Json.render(response), as: UTF8.self) + "\n").utf8)
        do {
          try FileHandle.standardOutput.write(contentsOf: payload)
        } catch {
          // Client closed stdout pipe; exit cleanly without raising an ObjC NSException.
          break
        }
      }
    }
    return 0
  }

  static func serve(_ config: AppConfig, _ paths: Paths) async -> Int32 {
    await serve(paths)
  }

  private enum ParsedLine {
    case request([String: Any])
    case error([String: Any])
  }

  private static func parseLine(_ line: String) -> ParsedLine {
    let parsed: Any
    do {
      parsed = try JSONSerialization.jsonObject(with: Data(line.utf8))
    } catch {
      return .error(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error: each line must be valid JSON."]])
    }
    guard let request = parsed as? [String: Any] else {
      return .error(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request: JSON-RPC 2.0 message must be a JSON object."]])
    }
    return .request(request)
  }

  static func handle(line: String, config: AppConfig, paths: Paths) async -> [String: Any]? {
    switch parseLine(line) {
    case .error(let errorResponse): return errorResponse
    case .request(let request): return await handle(request: request, config: config, paths: paths)
    }
  }

  /// Returns the response, or nil for a notification that needs none.
  /// `caller` is the ancestry the allowlist is checked against: the client's own, or the
  /// freesky process that relayed the request to the detached instance.
  static func handle(request: [String: Any], config: AppConfig, paths: Paths, caller: [ProcessFacts] = Callers.chain()) async -> [String: Any]? {
    let hasId = request["id"] != nil
    let id: Any = request["id"] ?? NSNull()
    func reply(_ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
    func failure(_ code: Int, _ message: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]] }

    guard (request["jsonrpc"] as? String) == "2.0" else {
      return hasId ? failure(-32600, "Invalid Request: \"jsonrpc\" must be \"2.0\".") : nil
    }
    guard let method = request["method"] as? String, !method.isEmpty else {
      return hasId ? failure(-32600, "Invalid Request: \"method\" must be a non-empty string.") : nil
    }
    if method.hasPrefix("notifications/") { return nil }
    guard hasId else { return nil }

    let params: [String: Any]
    if let rawParams = request["params"], !(rawParams is NSNull) {
      guard let dict = rawParams as? [String: Any] else {
        return failure(-32602, "Invalid params: \"params\" must be a JSON object.")
      }
      params = dict
    } else {
      params = [:]
    }

    switch method {
    case "initialize":
      let requested = params["protocolVersion"] as? String
      let version = requested.flatMap { protocolVersions.contains($0) ? $0 : nil } ?? protocolVersions.last!
      return reply([
        "protocolVersion": version,
        "capabilities": ["tools": ["listChanged": false]],
        "serverInfo": ["name": "freesky", "version": freeskyVersion],
      ])
    case "ping":
      return reply([:])
    case "tools/list":
      return reply(["tools": tools(config, paths, caller: caller).map(\.json)])
    case "resources/list":
      return reply(["resources": []])
    case "resources/templates/list":
      return reply(["resourceTemplates": []])
    case "prompts/list":
      return reply(["prompts": []])
    case "tools/call":
      guard let name = params["name"] as? String, !name.isEmpty else {
        return failure(-32602, "Invalid params: \"name\" must be a non-empty string.")
      }
      let toolArguments: [String: Any]
      if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
        guard let dict = rawArgs as? [String: Any] else {
          return failure(-32602, "Invalid params: \"arguments\" must be a JSON object.")
        }
        toolArguments = dict
      } else {
        toolArguments = [:]
      }
      guard let tool = tools(config, paths, caller: caller).first(where: { $0.name == name }) else {
        return failure(-32602, "Unknown tool: \(name)")
      }
      do {
        return reply(["content": try await tool.handler(toolArguments)])
      } catch let error as FreeSkyError {
        return reply(["content": textContent(error.json), "isError": true])
      } catch {
        return reply(["content": textContent(FreeSkyError("internalError", error.localizedDescription).json), "isError": true])
      }
    default:
      return failure(-32601, "Method not found: \(method)")
    }
  }

  /// A request handed elsewhere: the detached instance answers it.
  typealias Relay = (_ request: [String: Any]) async throws -> [String: Any]?

  /// Answers one incoming line. A request is answered here first, because it may need no macOS
  /// grant at all; one that stops on a grant this process lacks is relayed to the detached instance,
  /// which macOS judges by FreeSky's own grants. `handoff` decides that and exists to be replaced in tests.
  static func route(
    line: String, config: AppConfig, paths: Paths, relay: Relay? = nil, handoff: (([String: Any]?) -> Bool)? = nil
  ) async -> [String: Any]? {
    let request: [String: Any]
    switch parseLine(line) {
    case .error(let errorResponse): return errorResponse
    case .request(let parsed): request = parsed
    }
    let response = await handle(request: request, config: config, paths: paths)
    guard (handoff ?? Handoff.needed(forResponse:))(response) else { return response }
    if let relay {
      return await relayCall(request, config: config, relay: relay)
    }
    // Distinguish a hard permission failure from a warning-only success (e.g. AX tree read succeeded,
    // only Screen Recording warned). Never re-execute mutating tools on a warning, and never discard
    // a working local AX read if the detached worker cannot improve on Screen Recording.
    let isError = (response?["result"] as? [String: Any])?["isError"] as? Bool == true
    if !isError {
      let toolName = (request["params"] as? [String: Any])?["name"] as? String ?? ""
      guard toolName == "get_app_state" else { return response }
      return await relayIfCapable(request, fallback: response, config: config, paths: paths)
    }
    return await relayCall(request, config: config, relay: detached(config, paths))
  }

  /// Relays a read-only `get_app_state` warning handoff only if the worker actually holds both
  /// Accessibility and Screen Recording; otherwise returns the working local response.
  private static func relayIfCapable(
    _ request: [String: Any], fallback: [String: Any]?, config: AppConfig, paths: Paths
  ) async -> [String: Any]? {
    guard request["id"] != nil else { return nil }
    do {
      try Commands.authorize(config)
      let conn = try await shared(config, paths)
      if !conn.status.accessibility || !conn.status.screenRecording { _ = try await conn.refresh() }
      guard conn.status.accessibility && conn.status.screenRecording else { return fallback }
      let result = try await conn.call("mcp", ["request": request])
      return (result["response"] as? [String: Any]) ?? fallback
    } catch {
      return fallback
    }
  }

  /// The caller is admitted here, on its own ancestry; the detached instance checks it again.
  private static func relayCall(_ request: [String: Any], config: AppConfig, relay: Relay) async -> [String: Any]? {
    let id: Any = request["id"] ?? NSNull()
    guard request["id"] != nil else { return nil }
    do {
      try Commands.authorize(config)
      return try await relay(request)
    } catch {
      let reported = error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)
      return ["jsonrpc": "2.0", "id": id, "result": ["content": textContent(reported.json), "isError": true]]
    }
  }

  /// The connection this process keeps to the detached instance.
  private static var connection: WorkerConnection?

  private static func shared(_ config: AppConfig, _ paths: Paths) async throws -> WorkerConnection {
    if let existing = connection {
      if existing.build == FreeSky.installedBuild { return existing }
      // FreeSky was upgraded on disk; drop the stale connection so connect() retires the old worker.
      connection = nil
    }
    let opened = try await Worker.connect(config: config, paths: paths)
    connection = opened
    return opened
  }

  private static func forward(_ request: [String: Any], over connection: WorkerConnection) async throws -> [String: Any]? {
    // A grant can arrive while this session is open, so "not granted" is never a remembered answer.
    if !connection.status.accessibility { _ = try await connection.refresh() }
    guard connection.status.accessibility else { throw Remediation.denied(Permission.accessibility, launcher: nil) }
    let result = try await connection.call("mcp", ["request": request])
    return result["response"] as? [String: Any]
  }

  /// The detached instance exits when it has been unused for a while, so a long-lived session may
  /// find it gone: that starts it again, once.
  private static func detached(_ config: AppConfig, _ paths: Paths) -> Relay {
    { request in
      do {
        return try await forward(request, over: try await shared(config, paths))
      } catch let error as FreeSkyError where error.code == "workerUnavailable" {
        connection = nil
        return try await forward(request, over: try await shared(config, paths))
      }
    }
  }

  /// Fetches read-only app state via the detached worker when local lacks Screen Recording,
  /// used by `return_state: true` so a mutating action is never re-executed just for a screenshot.
  private static func detachedStateContent(
    app: String, windowId: UInt32?, foreground: Bool, config: AppConfig, paths: Paths
  ) async -> [[String: Any]]? {
    do {
      let conn = try await shared(config, paths)
      if !conn.status.accessibility || !conn.status.screenRecording { _ = try await conn.refresh() }
      guard conn.status.accessibility && conn.status.screenRecording else { return nil }
      var args: [String: Any] = [
        "app": app, "screenshot": true, "launch": false, "foreground": foreground,
        "disable_diff": false, "wait_for_settle": true,
      ]
      if let windowId { args["window_id"] = Int(windowId) }
      let req: [String: Any] = ["jsonrpc": "2.0", "id": 0, "method": "tools/call", "params": ["name": "get_app_state", "arguments": args]]
      let result = try await conn.call("mcp", ["request": req])
      guard let response = result["response"] as? [String: Any],
        let inner = response["result"] as? [String: Any],
        inner["isError"] as? Bool != true,
        let blocks = inner["content"] as? [[String: Any]]
      else { return nil }
      return blocks
    } catch {
      return nil
    }
  }

  // MARK: Content

  private static func textContent(_ value: Any) -> [[String: Any]] {
    [["type": "text", "text": String(decoding: Json.render(value), as: UTF8.self)]]
  }

  /// The observation as a model reads it: optional app-specific instructions, a short header,
  /// the accessibility text, then the screenshot.
  static func stateContent(_ result: [String: Any]) -> [[String: Any]] {
    var header = result
    let tree = header.removeValue(forKey: "text") as? String ?? ""
    let instructions = header.removeValue(forKey: "app_instructions") as? String
    var content: [[String: Any]] = []
    if let instructions, !instructions.isEmpty {
      content.append(["type": "text", "text": "<app_specific_instructions>\n\(instructions)\n</app_specific_instructions>"])
    }
    content.append(["type": "text", "text": String(decoding: Json.render(header), as: UTF8.self)])
    if !tree.isEmpty { content.append(["type": "text", "text": tree]) }
    if let path = (result["screenshot"] as? [String: Any])?["path"] as? String,
      let data = FileManager.default.contents(atPath: path)
    {
      content.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"])
    }
    return content
  }

  private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
    ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
  }

  private static func string(_ description: String, enum values: [String]? = nil) -> [String: Any] {
    var prop: [String: Any] = ["type": "string", "description": description]
    if let values { prop["enum"] = values }
    return prop
  }

  private static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> [String: Any] {
    var prop: [String: Any] = ["type": "integer", "description": description]
    if let minimum { prop["minimum"] = minimum }
    if let maximum { prop["maximum"] = maximum }
    return prop
  }

  private static func number(_ description: String, minimum: Double? = nil, maximum: Double? = nil) -> [String: Any] {
    var prop: [String: Any] = ["type": "number", "description": description]
    if let minimum { prop["minimum"] = minimum }
    if let maximum { prop["maximum"] = maximum }
    return prop
  }
  private static func boolean(_ description: String) -> [String: Any] { ["type": "boolean", "description": description] }

  private static let readOnlyAnnotations: [String: Any] = [
    "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true,
  ]
  private static let actionAnnotations: [String: Any] = [
    "readOnlyHint": false, "destructiveHint": false, "openWorldHint": true,
  ]

  // MARK: Tools

  static func tools(_ config: AppConfig, _ paths: Paths, caller: [ProcessFacts]) -> [McpTool] {
    let app = string("App to act on: an id from list_apps (bundle identifier), an app name, or an app path.")
    let index = integer("element_index of an element from the latest get_app_state of this app.", minimum: 0)
    let x = number("x in pixels of the latest screenshot, origin top-left.")
    let y = number("y in pixels of the latest screenshot, origin top-left.")
    let foreground = boolean("Bring the app to the front before delivering input. Use it when an app ignores background input.")
    let returnState = boolean("Also return the app state after the action, as get_app_state would. Saves a round trip.")
    let actionResult = "On success returns ok: true and delivered: \"background\" when the events were posted to the app without bringing it to the front, "
      + "or \"foreground\". focus is \"active\" when the app in the background was told for this action that it became active, or that the keyboard is its again, "
      + "and \"held\" when it believed that already. "
      + "user_window_put_back is true when a window of the app had come over the window being used and that was put back in front. "
      + "Whether the app acted on the events is for get_app_state to tell."
    let axActionResult = "On success returns ok: true and the element_index operated on. Call get_app_state (or pass return_state: true) to verify UI changes."

    func act(
      _ name: String, _ description: String, properties: [String: Any], required: [String],
      _ run: @escaping @MainActor (Args) async throws -> [String: Any]
    ) -> McpTool {
      var properties = properties
      properties["return_state"] = returnState
      return McpTool(
        name: name, description: description, inputSchema: schema(properties, required: required),
        annotations: actionAnnotations,
        handler: { values in
          try Commands.authorize(config, chain: caller)
          let arguments = Args(values: values)
          let appName = try arguments.string("app") ?? ""
          let shouldReturnState = try arguments.bool("return_state") == true
          let stateForeground = try arguments.bool("foreground") ?? false
          let actionOutput = try await run(arguments)
          var content = textContent(actionOutput)
          if shouldReturnState {
            let observedWindow = await Commands.lastObservedWindowId(paths, app: appName)
            do {
              let stateResult = try await Commands.state(
                config, paths, app: appName, windowId: observedWindow, screenshot: true, launch: false, foreground: stateForeground,
                disableDiff: false, waitForSettle: true
              )
              if Handoff.needed(forWarnings: stateResult["warnings"]),
                let upgraded = await detachedStateContent(app: appName, windowId: observedWindow, foreground: stateForeground, config: config, paths: paths)
              {
                content += upgraded
              } else {
                content += stateContent(stateResult)
              }
            } catch {
              // The action itself already succeeded; report post-action state error as a warning block instead of failing the action.
              let reported = error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)
              content += textContent(["return_state_error": reported.json])
            }
          }
          return content
        }
      )
    }

    return [
      McpTool(
        name: "list_apps",
        description: "List apps on this Mac (running apps first, followed by installed apps), with the id (bundle identifier) and display_name the other calls take. "
          + "Pass include_installed false to see only running apps.",
        inputSchema: schema(["include_installed": boolean("Also list installed apps that are not running. Default true.")]),
        annotations: readOnlyAnnotations,
        handler: { values in
          try Commands.authorize(config, chain: caller)
          let arguments = Args(values: values)
          return textContent(Commands.listApps(includeInstalled: try arguments.bool("include_installed") ?? true))
        }
      ),
      McpTool(
        name: "get_app_state",
        description: "Observe one window of an app: its accessibility tree as numbered text (including any open popup menus, sheets, or popovers; structural diff on subsequent calls of the same window unless disable_diff is true), "
          + "a window screenshot (including attached popovers/sheets) and the app's other windows. Opens the app when it is not running. "
          + "Call it again after actions and before deciding what to do next, and use element_index values only from the latest result. "
          + "x and y in the other calls are pixels in this screenshot.",
        inputSchema: schema([
          "app": app,
          "window_id": integer("Window to observe. Defaults to the app's main window.", minimum: 0),
          "screenshot": boolean("Include a window screenshot. Needs Screen Recording permission. Default true."),
          "launch": boolean("Open the app when it is not running. Default true."),
          "foreground": boolean("Bring the app to the front before reading it. Some apps expose no accessibility tree in the background. Default false."),
          "disable_diff": boolean("Return the full accessibility tree instead of an incremental diff from the previous snapshot of this window. Default false."),
          "disableDiff": boolean("Alias for disable_diff."),
          "wait_for_settle": boolean("Wait briefly for UI updates or busy indicators to settle before reading the tree. Default false."),
        ], required: ["app"]),
        annotations: readOnlyAnnotations,
        handler: { values in
          try Commands.authorize(config, chain: caller)
          let arguments = Args(values: values)
          let windowId: UInt32?
          if let rawWindow = try arguments.int("window_id") {
            guard let valid = UInt32(exactly: rawWindow) else {
              throw FreeSkyError("invalidArgument", "Argument 'window_id' must be a non-negative integer.")
            }
            windowId = valid
          } else {
            windowId = nil
          }
          let disableDiff = try arguments.bool("disable_diff") ?? arguments.bool("disableDiff") ?? false
          let waitForSettle = try arguments.bool("wait_for_settle") ?? false
          return stateContent(try await Commands.state(
            config, paths, app: try arguments.string("app") ?? "", windowId: windowId,
            screenshot: try arguments.bool("screenshot") ?? true, launch: try arguments.bool("launch") ?? true,
            foreground: try arguments.bool("foreground") ?? false,
            disableDiff: disableDiff, waitForSettle: waitForSettle
          ))
        }
      ),
      act(
        "click", "Click in an app. Prefer element_index; use x and y from the screenshot when an element has no usable index. " + actionResult,
        properties: [
          "app": app, "element_index": index, "x": x, "y": y,
          "mouse_button": string("Mouse button to click (\"left\"/\"l\", \"right\"/\"r\", \"middle\"/\"m\"). Default \"left\".", enum: ["left", "right", "middle", "l", "r", "m"]),
          "click_count": integer("Clicks: 1 (default), 2 or 3.", minimum: 1, maximum: 3),
          "modifiers": string("Modifier keys held during the click, for example \"super\", \"cmd+shift\", or \"Control_L+Shift_L\"."),
          "key": string("Key or modifier held during the click (Codex alias for modifiers, or a non-modifier key such as \"a\")."),
          "duration": number("Hold the mouse button down for this many seconds before releasing (0 to 10).", minimum: 0, maximum: 10),
          "foreground": foreground,
        ],
        required: ["app"],
        { arguments in
          try await Commands.click(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index"),
            x: try arguments.double("x"), y: try arguments.double("y"),
            mouseButton: try arguments.string("mouse_button") ?? "left", count: try arguments.int("click_count") ?? 1,
            modifiers: try arguments.string("modifiers"), foreground: try arguments.bool("foreground"),
            heldKey: try arguments.string("key"), duration: try arguments.double("duration")
          )
        }
      ),
      act(
        "drag", "Drag from one screenshot point to another with the left mouse button, or from an element's centre. " + actionResult,
        properties: [
          "app": app, "element_index": index, "from_x": x, "from_y": y,
          "to_x": number("x to release at, in screenshot pixels."), "to_y": number("y to release at, in screenshot pixels."),
          "foreground": foreground,
        ],
        required: ["app", "to_x", "to_y"],
        { arguments in
          try await Commands.drag(
            config, paths, app: try arguments.string("app") ?? "", fromIndex: try arguments.int("element_index"),
            fromX: try arguments.double("from_x"), fromY: try arguments.double("from_y"),
            toX: try arguments.double("to_x"), toY: try arguments.double("to_y"),
            mouseButton: "left", foreground: try arguments.bool("foreground")
          )
        }
      ),
      act(
        "scroll", "Scroll in an app at an element or screenshot point (the window centre when neither is given). One page is about 30 lines; fractional pages such as 0.5 are supported. " + actionResult,
        properties: [
          "app": app, "element_index": index, "x": x, "y": y,
          "direction": string("Direction to scroll (\"up\"/\"u\", \"down\"/\"d\", \"left\"/\"l\", \"right\"/\"r\").", enum: ["up", "down", "left", "right", "u", "d", "l", "r"]),
          "pages": number("Pages to scroll (fractional values like 0.5 supported). Default 1.", minimum: 0.01, maximum: 333),
          "lines": integer("Lines to scroll instead of pages.", minimum: 1, maximum: 10_000),
          "foreground": foreground,
        ],
        required: ["app", "direction"],
        { arguments in
          guard let dir = try arguments.string("direction") else {
            throw FreeSkyError("invalidArgument", "direction is required: up, down, left or right.")
          }
          return try await Commands.scroll(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index"),
            x: try arguments.double("x"), y: try arguments.double("y"),
            direction: dir, pages: try arguments.double("pages"), lines: try arguments.int("lines"),
            foreground: try arguments.bool("foreground")
          )
        }
      ),
      act(
        "type_text", "Type text into the app's focused control. Newlines press Return, which may submit a form; use set_value for multiline content. " + actionResult,
        properties: ["app": app, "element_index": integer("Focus this element first.", minimum: 0), "text": string("Text to type."), "foreground": foreground],
        required: ["app", "text"],
        { arguments in
          try await Commands.typeText(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index"),
            text: try arguments.string("text") ?? "", foreground: try arguments.bool("foreground")
          )
        }
      ),
      act(
        "press_key", "Press a key or key combination in an app, with xdotool/Codex names: \"a\", \"Return\", \"Tab\", \"super+c\", \"Control_L+a\", \"Super_L+d\", \"Up\", \"KP_0\". " + actionResult,
        properties: [
          "app": app,
          "element_index": integer("Focus this element first.", minimum: 0),
          "key": string("Key to press."),
          "duration": number("Hold the key down for this many seconds before releasing (0 to 10).", minimum: 0, maximum: 10),
          "foreground": foreground,
        ],
        required: ["app", "key"],
        { arguments in
          try await Commands.pressKey(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index"),
            key: try arguments.string("key") ?? "", foreground: try arguments.bool("foreground"),
            duration: try arguments.double("duration")
          )
        }
      ),
      act(
        "paste", "Paste text into the app's focused control through the system clipboard, then restore the previous clipboard contents. "
          + "Prefer it over type_text for formatted or multiline content. " + actionResult,
        properties: [
          "app": app, "element_index": integer("Focus this element first.", minimum: 0), "text": string("Content to paste."),
          "format": string("Clipboard format (\"md\" renders Markdown as rich RTF/HTML). Default \"text\".", enum: ["text", "md", "html"]),
          "foreground": foreground,
        ],
        required: ["app", "text"],
        { arguments in
          try await Commands.paste(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index"),
            text: try arguments.string("text") ?? "", format: try arguments.string("format") ?? "text",
            foreground: try arguments.bool("foreground")
          )
        }
      ),
      act(
        "set_value", "Set an element's value directly without typing, for example a text field's content. Search and browser address fields auto-submit by default unless submit is false. " + axActionResult,
        properties: [
          "app": app, "element_index": index, "value": string("Value to set."),
          "submit": boolean("Submit after setting the value (for search fields, defaults to true via config.input.autosubmitSearchFields)."),
        ],
        required: ["app", "element_index", "value"],
        { arguments in
          guard let val = try arguments.rawString("value") else {
            throw FreeSkyError("invalidArgument", "value is required (pass \"\" to clear).")
          }
          return try await Commands.setValue(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index") ?? -1,
            value: val, submit: try arguments.bool("submit")
          )
        }
      ),
      act(
        "select_text", "Select text inside an editable element. Use prefix or suffix when the text occurs more than once. "
          + "On success returns ok: true, element_index, selection_type, selected text, and focus (\"active\" or \"held\").",
        properties: [
          "app": app, "element_index": index, "text": string("Text to select."),
          "prefix": string("Text that comes right before it."), "suffix": string("Text that comes right after it."),
          "selection_type": string("What to select. Default \"text\".", enum: ["text", "cursor_before", "cursor_after"]),
        ],
        required: ["app", "element_index", "text"],
        { arguments in
          try await Commands.selectText(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index") ?? -1,
            text: try arguments.string("text") ?? "", prefix: try arguments.string("prefix"),
            suffix: try arguments.string("suffix"), selectionType: try arguments.string("selection_type") ?? "text"
          )
        }
      ),
      act(
        "perform_secondary_action", "Invoke an accessibility action an element offers besides a normal click, such as \"AXShowMenu\". "
          + "Use only actions listed in the element's `Secondary Actions`. " + axActionResult,
        properties: ["app": app, "element_index": index, "action": string("Action name from `Secondary Actions`.")],
        required: ["app", "element_index", "action"],
        { arguments in
          try await Commands.performSecondaryAction(
            config, paths, app: try arguments.string("app") ?? "", index: try arguments.int("element_index") ?? -1,
            action: try arguments.string("action") ?? ""
          )
        }
      ),
    ]
  }
}
