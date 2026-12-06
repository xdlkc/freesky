import Foundation

/// The command line: `freesky <command> [--options]`. Every command prints one
/// JSON object, or the error that stopped it, and exits 0 or 1.
@MainActor
enum FreeSky {
  enum Output { case json([String: Any]), text(String), nothing }

  /// `--key value`, `--key=value` and `--flag`. Which options take a value and which are switches
  /// is decided per command by `table`: `--text` is what `type` types, and a switch on `state`.
  struct Options {
    /// The options of one command, in the order the usage lists them: those that take a value,
    /// and the switches.
    struct Spec {
      var values: [String]
      var switches: [String]

      func knows(_ name: String) -> Bool {
        values.contains(name) || switches.contains(name) || Options.common.contains(name)
      }
    }

    /// Accepted by every command.
    private static let common: Set<String> = ["pretty", "help", "version"]

    /// By canonical command name. A command that is not listed is read without checking its options;
    /// running it is refused as an unknown command.
    static let table: [String: Spec] = [
      "doctor": Spec(values: [], switches: ["request-accessibility", "request-screen-recording"]),
      "config": Spec(values: [], switches: []),
      "stop": Spec(values: [], switches: []),
      "callers": Spec(values: [], switches: []),
      "apps": Spec(values: [], switches: ["all"]),
      "state": Spec(values: ["app", "window"], switches: ["no-screenshot", "no-launch", "foreground", "text", "diff", "no-diff", "settle"]),
      "click": Spec(values: ["app", "index", "x", "y", "button", "count", "modifiers", "key", "duration"], switches: ["foreground"]),
      "drag": Spec(values: ["app", "index", "x", "y", "to-x", "to-y"], switches: ["foreground"]),
      "scroll": Spec(values: ["app", "index", "x", "y", "direction", "pages", "lines"], switches: ["foreground"]),
      "type": Spec(values: ["app", "index", "text"], switches: ["foreground"]),
      "press": Spec(values: ["app", "index", "key", "duration"], switches: ["foreground"]),
      "paste": Spec(values: ["app", "index", "text", "format"], switches: ["foreground"]),
      "set-value": Spec(values: ["app", "index", "value"], switches: ["submit", "no-submit"]),
      "select-text": Spec(values: ["app", "index", "text", "prefix", "suffix", "selection-type"], switches: []),
      "perform-action": Spec(values: ["app", "index", "action"], switches: []),
      "mcp": Spec(values: [], switches: []),
      "serve": Spec(values: [], switches: []),
      "ui": Spec(values: [], switches: []),
      "selftest": Spec(values: [], switches: []),
    ]
    private static let canonical: [String: String] = [
      "get_app_state": "state", "list-apps": "apps", "list_apps": "apps", "type_text": "type", "press_key": "press",
      "set_value": "set-value", "select_text": "select-text", "perform_secondary_action": "perform-action",
    ]

    private(set) var values: [String: String] = [:]
    private(set) var positional: [String] = []
    /// The words as they were given, so the same command can be run again in another process.
    private(set) var arguments: [String] = []

    /// `invalidArgument` for an option the command does not have or that lacks its value, so a
    /// misspelt option stops the command instead of being ignored or read as another one.
    init(_ arguments: [String]) throws {
      self.arguments = arguments
      let command = arguments.first { !$0.hasPrefix("-") } ?? ""
      let spec = Options.table[command] ?? Options.canonical[command].flatMap { Options.table[$0] }
      var index = 0
      while index < arguments.count {
        let argument = arguments[index] == "-h" ? "--help" : arguments[index] == "-v" ? "--version" : arguments[index]
        guard argument.hasPrefix("--") else {
          if argument.hasPrefix("-") && argument != "-" {
            if let spec { throw Options.unknown(argument, of: command, spec: spec) }
            throw FreeSkyError("invalidArgument", "Unknown option '\(argument)'. Use --option syntax; run `freesky help` for usage.")
          }
          positional.append(argument)
          index += 1
          continue
        }
        let body = String(argument.dropFirst(2))
        if let equals = body.firstIndex(of: "=") {
          let name = String(body[..<equals])
          if let spec, !spec.knows(name) { throw Options.unknown(argument, of: command, spec: spec) }
          values[name] = String(body[body.index(after: equals)...])
          index += 1
          continue
        }
        let takesValue = spec.map { $0.values.contains(body) } ?? !Options.common.contains(body)
        if let spec, !spec.knows(body) { throw Options.unknown(argument, of: command, spec: spec) }
        if takesValue {
          guard index + 1 < arguments.count else { throw Options.missingValue(argument, of: command) }
          values[body] = arguments[index + 1]
          index += 2
        } else {
          // A switch, or an explicit `true`/`false` after it.
          let explicit = index + 1 < arguments.count ? arguments[index + 1].lowercased() : ""
          values[body] = ["true", "false"].contains(explicit) ? explicit : "true"
          index += ["true", "false"].contains(explicit) ? 2 : 1
        }
      }
    }

    private static func unknown(_ option: String, of command: String, spec: Spec) -> FreeSkyError {
      let listed = (spec.values.map { "--\($0)" } + spec.switches.map { "--\($0)" }).joined(separator: " ")
      return FreeSkyError(
        "invalidArgument",
        "Unknown option '\(option)' for `freesky \(command)`." + (listed.isEmpty ? " This command takes no options." : " Its options: \(listed).")
      )
    }

    private static func missingValue(_ option: String, of command: String) -> FreeSkyError {
      FreeSkyError("invalidArgument", "Option '\(option)' of `freesky \(command)` needs a value.")
    }

    func string(_ key: String) -> String? { nonEmpty(values[key]) }
    func int(_ key: String) -> Int? { values[key].flatMap { Int($0) } }
    func double(_ key: String) -> Double? { values[key].flatMap { Double($0) } }
    func bool(_ key: String) -> Bool { values[key] == "true" || values[key] == "1" }
    func optionalBool(_ key: String) -> Bool? {
      guard let raw = values[key]?.lowercased() else { return nil }
      return raw == "true" || raw == "1"
    }

    func parsedInt(_ key: String) throws -> Int? {
      guard let raw = values[key] else { return nil }
      guard let value = Int(raw) else {
        throw FreeSkyError("invalidArgument", "Option '--\(key)' must be an integer, got '\(raw)'.")
      }
      return value
    }

    func parsedDouble(_ key: String) throws -> Double? {
      guard let raw = values[key] else { return nil }
      guard let value = Double(raw), value.isFinite else {
        throw FreeSkyError("invalidArgument", "Option '--\(key)' must be a finite number, got '\(raw)'.")
      }
      return value
    }
  }

  static let usage = """
  freesky \(freeskyVersion) — observe and operate macOS apps through their accessibility trees

  Usage: freesky <command> [--options] [--pretty]

  Setup
    doctor [--request-accessibility] [--request-screen-recording]
                                        Check permissions and show the next step
    ui                                   Launch the FreeSky menu bar status app
    stop                                 Quit FreeSky's background instance now
    callers                              Show who is allowed to call FreeSky
    callers mode open|allowlist          Switch between all same-user agents (open) and allowlist
    callers allow|deny <bundle id|path>  Add or remove an allowed agent
    apps approval prompt|none            Require interactive approval before controlling each app, or disable
    config                               Show the config file path and contents

  Observe
    apps [--all]                        Running apps (--all: every installed app)
    state --app <id> [--window N] [--no-screenshot] [--no-launch] [--foreground] [--text] [--diff|--no-diff] [--settle]
                                        Accessibility tree with element indices and a screenshot

  Act (each needs --app; elements come from the latest `state`)
    click     --app <id> [--index N | --x X --y Y] [--button left|right|middle] [--count 1-3] [--modifiers super] [--key K] [--duration S]
    drag      --app <id> [--index N | --x X --y Y] --to-x X --to-y Y
    scroll    --app <id> [--index N | --x X --y Y] --direction up|down|left|right [--pages N] [--lines N]
    type      --app <id> --text "..." [--index N]
    press     --app <id> --key super+c [--duration S] [--index N]
    paste     --app <id> --text "..." [--format text|md|html] [--index N]
    set-value --app <id> --index N --value "..." [--submit|--no-submit]
    select-text --app <id> --index N --text "..." [--prefix ..] [--suffix ..] [--selection-type text|cursor_before|cursor_after]
    perform-action --app <id> --index N --action AXShowMenu

  For agents
    mcp                                  Serve the same operations over MCP on stdio

  Other
    selftest                             Run the checks that need no permissions
    help | version

  Actions accept --foreground to bring the app to the front first. So does state, for the
  apps that expose no accessibility tree while they are in the background. Pass --pretty
  to format JSON output.
  """

  static func run(arguments: [String]) async -> Int32 {
    let options: Options
    do {
      options = try Options(arguments)
    } catch {
      return failure(error, pretty: false, reportOnStdout: true)
    }
    let command = options.positional.first ?? ""
    if options.bool("help") || command == "help" {
      print(usage)
      return 0
    }
    if options.bool("version") || command == "version" {
      print(freeskyVersion)
      return 0
    }
    guard !command.isEmpty else {
      try? FileHandle.standardError.write(contentsOf: Data(usage.utf8))
      return 2
    }
    let paths = Paths.current()
    let pretty = options.bool("pretty")

    if command == "ui" {
      MenuBarApp.run(paths: paths)
    }
    // The MCP stream owns stdout: nothing else may be printed in this mode.
    if command == "mcp" {
      return await McpServer.serve(paths)
    }
    // `serve` is the detached instance's loop. No other freesky process runs it directly: they start it
    // as FreeSky's own app through LaunchServices, which is what gives it FreeSky's privacy grants.
    if command == "serve" {
      return await Worker.serve(paths: paths)
    }
    if command == "selftest" {
      let summary = await SelfTest.run()
      print(String(decoding: Json.render(summary, pretty: pretty), as: UTF8.self))
      return summary["ok"] as? Bool == true ? 0 : 1
    }
    do {
      switch try await execute(command, options, paths) {
      case .json(let object):
        print(String(decoding: Json.render(object, pretty: pretty), as: UTF8.self))
      case .text(let value):
        print(value)
      case .nothing:
        break
      }
      return 0
    } catch {
      return failure(error, pretty: pretty, reportOnStdout: true)
    }
  }

  private static func failure(_ error: Error, pretty: Bool, reportOnStdout: Bool) -> Int32 {
    let reported = error as? FreeSkyError ?? FreeSkyError("internalError", error.localizedDescription)
    try? FileHandle.standardError.write(contentsOf: Data(("freesky: \(reported.code): \(reported.message)\n").utf8))
    if reportOnStdout {
      print(String(decoding: Json.render(["ok": false, "error": reported.json], pretty: pretty), as: UTF8.self))
    }
    return 1
  }

  /// Runs a command. It runs here first, because it may need no macOS grant at all; when it stops
  /// on a grant this process lacks, it is handed to the detached instance. macOS judges this process
  /// by the app that launched it, and the detached instance by FreeSky itself.
  static func execute(_ command: String, _ options: Options, _ paths: Paths) async throws -> Output {
    do {
      let output = try await executeLocally(command, options, paths, caller: Callers.chain())
      if case .json(let object) = output, Handoff.needed(forWarnings: object["warnings"]) {
        // Local execution succeeded (e.g. AX tree read) and only warned about Screen Recording.
        // Relay only when the detached instance actually holds both grants, so we never discard
        // a working local result or walk the tree twice when neither has Screen Recording.
        if let relayed = try? await Worker.runIfCapable(
          options.arguments, requireScreenRecording: true, config: try AppConfig.load(paths), paths: paths
        ) {
          return relayed
        }
      }
      return output
    } catch where Handoff.needed(for: error) {
      return try await Worker.run(options.arguments, config: try AppConfig.load(paths), paths: paths)
    }
  }

  /// Tells builds apart: an executable's size and modification time.
  nonisolated static func build(of executable: String) -> String {
    let attributes = try? FileManager.default.attributesOfItem(atPath: executable)
    let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
    let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return "\(size)-\(Int(modified))"
  }

  /// The build this process runs. Read once: after an update the file on disk is another build,
  /// while this process still runs the one it started with.
  nonisolated static let build = build(of: Callers.ownExecutable())

  /// The build a detached instance is started from: FreeSky's app bundle as it is on disk now.
  /// Read every time, for the same reason.
  nonisolated static var installedBuild: String {
    build(of: appBundle().flatMap { Bundle(url: $0)?.executableURL?.path } ?? Callers.ownExecutable())
  }

  /// The app bundle this executable lives in, or nil for a bare executable.
  /// Found through the real path: started through the command symlink, `Bundle.main` is the link's folder.
  nonisolated static func appBundle() -> URL? {
    let macos = URL(fileURLWithPath: Callers.ownExecutable()).deletingLastPathComponent()
    guard macos.lastPathComponent == "MacOS", macos.deletingLastPathComponent().lastPathComponent == "Contents" else { return nil }
    let bundle = macos.deletingLastPathComponent().deletingLastPathComponent()
    return bundle.pathExtension == "app" && FileManager.default.fileExists(atPath: bundle.path) ? bundle : nil
  }

  /// Runs a command in this process on behalf of `caller`, whose ancestry the allowlist is checked against.
  static func executeLocally(_ command: String, _ options: Options, _ paths: Paths, caller: [ProcessFacts]) async throws -> Output {
    let missingApp = FreeSkyError("invalidArgument", "Pass --app with an app id from `freesky apps`, an app name, or an app path.")
    switch command {
    case "doctor":
      return .json(try await Commands.doctor(
        AppConfig.load(paths), paths,
        requestAccessibility: options.bool("request-accessibility"),
        requestScreenRecording: options.bool("request-screen-recording")
      ))
    case "config":
      let config = try AppConfig.load(paths)
      let encoded = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
      return .json(["path": paths.configFile.path, "config": Json.object(encoded) ?? [:]])
    case "stop":
      return .json(try await Worker.stop(paths: paths))
    case "callers":
      let config = try AppConfig.load(paths)
      let subcommand = options.positional.count > 1 ? options.positional[1] : ""
      switch subcommand {
      case "":
        let chain = Callers.chain()
        return .json([
          "mode": config.callers.mode, "allow": config.callers.allow, "chain": Callers.describe(chain),
          "admitted": Callers.evaluate(config, chain: chain) == nil, "config": paths.configFile.path,
        ])
      case "allow", "deny":
        guard options.positional.count > 2 else {
          throw FreeSkyError("invalidArgument", "Usage: freesky callers allow|deny <bundle identifier or executable path>")
        }
        return .json(try Commands.allowCaller(paths, options.positional[2], remove: subcommand == "deny"))
      case "mode":
        guard options.positional.count > 2 else {
          throw FreeSkyError("invalidArgument", "Usage: freesky callers mode <open|allowlist>")
        }
        return .json(try Commands.setCallerMode(paths, options.positional[2]))
      default:
        throw FreeSkyError(
          "invalidArgument",
          "Unknown callers subcommand '\(subcommand)'. Use `freesky callers`, `freesky callers mode <open|allowlist>`, or `freesky callers allow|deny <bundle id|path>`."
        )
      }
    case "apps", "list-apps", "list_apps":
      let subcommand = options.positional.count > 1 ? options.positional[1] : ""
      if subcommand == "approval" {
        guard options.positional.count > 2 else {
          throw FreeSkyError("invalidArgument", "Usage: freesky apps approval <prompt|none>")
        }
        return .json(try Commands.setAppApproval(options.positional[2], paths: paths))
      }
      if !subcommand.isEmpty {
        throw FreeSkyError(
          "invalidArgument",
          "Unknown apps subcommand '\(subcommand)'. Use `freesky apps [--all]` or `freesky apps approval <prompt|none>`."
        )
      }
      let config = try AppConfig.load(paths)
      try Commands.authorize(config, chain: caller)
      return .json(Commands.listApps(includeInstalled: options.bool("all")))
    case "state", "get_app_state":
      let config = try AppConfig.load(paths)
      try Commands.authorize(config, chain: caller)
      guard let app = options.string("app") else { throw missingApp }
      let windowId: UInt32?
      if let rawWindow = try options.parsedInt("window") {
        guard let valid = UInt32(exactly: rawWindow) else {
          throw FreeSkyError("invalidArgument", "Option '--window' must be a non-negative integer, got \(rawWindow).")
        }
        windowId = valid
      } else {
        windowId = nil
      }
      // CLI defaults to full tree (`disableDiff: true`) for backwards compatibility with scripts unless `--diff` is passed.
      let disableDiff: Bool
      if options.bool("no-diff") {
        disableDiff = true
      } else if let wantDiff = options.optionalBool("diff") {
        disableDiff = !wantDiff
      } else {
        disableDiff = true
      }
      let result = try await Commands.state(
        config, paths, app: app, windowId: windowId,
        screenshot: !options.bool("no-screenshot"),
        launch: !options.bool("no-launch"),
        foreground: options.bool("foreground"),
        disableDiff: disableDiff,
        waitForSettle: options.bool("settle")
      )
      return options.bool("text") ? .text(formatStateText(result)) : .json(result)
    default: break
    }

    // Every action admits the caller first, then runs against the last observation of the app.
    guard FreeSky.actionCommands.contains(command) else {
      throw FreeSkyError("unknownCommand", "Unknown command '\(command)'. Run `freesky help` for the list.", details: ["command": command])
    }
    let config = try AppConfig.load(paths)
    try Commands.authorize(config, chain: caller)
    guard let app = options.string("app") else { throw missingApp }
    let index = try options.parsedInt("index")
    let x = try options.parsedDouble("x")
    let y = try options.parsedDouble("y")
    let foreground: Bool? = options.optionalBool("foreground")
    switch command {
    case "click":
      return .json(try await Commands.click(
        config, paths, app: app, index: index, x: x, y: y,
        mouseButton: options.string("button") ?? "left", count: try options.parsedInt("count") ?? 1,
        modifiers: options.string("modifiers"), foreground: foreground,
        heldKey: options.string("key"), duration: try options.parsedDouble("duration")
      ))
    case "drag":
      return .json(try await Commands.drag(
        config, paths, app: app, fromIndex: index, fromX: x, fromY: y,
        toX: try options.parsedDouble("to-x"), toY: try options.parsedDouble("to-y"), mouseButton: "left", foreground: foreground
      ))
    case "scroll":
      guard let dir = options.string("direction") else {
        throw FreeSkyError("invalidArgument", "Option '--direction' is required (up, down, left, or right).")
      }
      return .json(try await Commands.scroll(
        config, paths, app: app, index: index, x: x, y: y, direction: dir,
        pages: try options.parsedDouble("pages"), lines: try options.parsedInt("lines"), foreground: foreground
      ))
    case "type", "type_text":
      return .json(try await Commands.typeText(config, paths, app: app, index: index, text: options.string("text") ?? "", foreground: foreground))
    case "press", "press_key":
      return .json(try await Commands.pressKey(
        config, paths, app: app, index: index, key: options.string("key") ?? "",
        foreground: foreground, duration: try options.parsedDouble("duration")
      ))
    case "paste":
      return .json(try await Commands.paste(
        config, paths, app: app, index: index, text: options.string("text") ?? "",
        format: options.string("format") ?? "text", foreground: foreground
      ))
    case "set-value", "set_value":
      guard let value = options.values["value"] else {
        throw FreeSkyError("invalidArgument", "Option '--value' is required for `freesky set-value` (use --value \"\" to clear).")
      }
      let submit: Bool? = options.bool("no-submit") ? false : options.optionalBool("submit")
      return .json(try await Commands.setValue(config, paths, app: app, index: index ?? -1, value: value, submit: submit))
    case "select-text", "select_text":
      return .json(try await Commands.selectText(
        config, paths, app: app, index: index ?? -1, text: options.string("text") ?? "",
        prefix: options.string("prefix"), suffix: options.string("suffix"),
        selectionType: options.string("selection-type") ?? "text"
      ))
    case "perform-action", "perform_secondary_action":
      return .json(try await Commands.performSecondaryAction(config, paths, app: app, index: index ?? -1, action: options.string("action") ?? ""))
    default:
      throw FreeSkyError("unknownCommand", "Unknown command '\(command)'. Run `freesky help` for the list.", details: ["command": command])
    }
  }

  private static func formatStateText(_ result: [String: Any]) -> String {
    var parts: [String] = []
    if let windows = result["windows"] as? [[String: Any]], windows.count > 1 {
      let activeId = (result["window"] as? [String: Any])?["id"] as? Int
      let summary = windows.compactMap { win -> String? in
        guard let id = win["id"] as? Int else { return nil }
        let title = (win["title"] as? String ?? "").replacingOccurrences(of: "\"", with: "\\\"")
        let suffix = (id == activeId) ? " (active)" : ""
        return "[\(id)] \"\(title)\"\(suffix)"
      }.joined(separator: ", ")
      if !summary.isEmpty {
        parts.append("# windows: \(summary)")
      }
    }
    if let instructions = result["app_instructions"] as? String, !instructions.isEmpty {
      parts.append("<app_specific_instructions>\n\(instructions)\n</app_specific_instructions>")
    }
    let text = result["text"] as? String ?? ""
    if !text.isEmpty {
      parts.append(text)
    }
    return parts.joined(separator: "\n")
  }

  nonisolated private static let actionCommands: Set<String> = [
    "click", "drag", "scroll", "type", "type_text", "press", "press_key", "paste", "set-value", "set_value",
    "select-text", "select_text", "perform-action", "perform_secondary_action",
  ]
}
