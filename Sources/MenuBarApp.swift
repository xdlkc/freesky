import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Unified macOS menu bar UI shown when `FreeSky.app` is launched directly
/// (from Finder/Spotlight/`open -a FreeSky`), via `freesky ui`, or attached
/// when a running `freesky serve` instance is reopened from Finder.
@MainActor
enum MenuBarApp {
  private final class SignalFlag: @unchecked Sendable {
    var fired = false
  }

  private static var controller: Controller?
  private static let signalQueue = DispatchQueue(label: "io.freesky.menubar.signal")
  private static var signalSources: [DispatchSourceSignal] = []
  private static var signalInstalled = false

  static func run(paths: Paths) -> Never {
    installSignalHandlers()
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let instance = Controller(paths: paths, startEmbeddedWorker: true)
    controller = instance
    app.delegate = instance
    app.run()
    cleanupForExit()
    exit(0)
  }

  /// Attaches the menu bar status item to an already-running `NSApplication` (e.g. `Worker.serve`
  /// receiving `applicationShouldHandleReopen` when the user clicks `FreeSky.app` in Finder).
  static func attachStatusItem(paths: Paths) {
    if let existing = controller {
      existing.ensureStatusItem()
      existing.refreshStatusAndMenu()
      return
    }
    let instance = Controller(paths: paths, startEmbeddedWorker: false)
    controller = instance
    instance.ensureStatusItem()
    instance.refreshStatusAndMenu()
  }

  private static func installSignalHandlers() {
    guard !signalInstalled else { return }
    signalInstalled = true

    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)

    let queue = signalQueue
    let flag = SignalFlag()
    for sig in [SIGTERM, SIGINT] {
      let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
      source.setEventHandler {
        guard !flag.fired else { return }
        flag.fired = true

        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            cleanupForExit()
            if let app = NSApp, app.isRunning {
              app.terminate(nil)
            } else {
              Darwin.exit(0)
            }
          }
        }

        // Failsafe in case a modal menu or alert prevents `NSApp.terminate` from completing promptly.
        queue.asyncAfter(deadline: .now() + 1.5) {
          Darwin.exit(0)
        }
      }
      source.resume()
      signalSources.append(source)
    }
  }

  private static func cleanupForExit() {
    controller?.stopRefreshTimer()
    Worker.stopEmbedded()
    ControlOverlay.shared.hide()
    AppFocuses.shutdown()
  }

  @MainActor
  private final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let paths: Paths
    private let startEmbeddedWorkerOnLaunch: Bool
    private var embeddedWorkerStarted = false
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var copiedNoticeUntil: Date?
    private var refreshTimer: Timer?
    private var isMenuOpen = false
    private var lastRenderedActive = false
    private var lastRenderedAppLabel: String?

    init(paths: Paths, startEmbeddedWorker: Bool) {
      self.paths = paths
      self.startEmbeddedWorkerOnLaunch = startEmbeddedWorker
      super.init()
      menu.delegate = self
      menu.autoenablesItems = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
      if startEmbeddedWorkerOnLaunch {
        embeddedWorkerStarted = Worker.startEmbedded(paths: paths)
      }
      ensureStatusItem()
      refreshStatusAndMenu()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
      ensureStatusItem()
      refreshStatusAndMenu()
      return false
    }

    func applicationWillTerminate(_ notification: Notification) {
      stopRefreshTimer()
      if embeddedWorkerStarted {
        Worker.stopEmbedded()
        embeddedWorkerStarted = false
      }
      ControlOverlay.shared.hide()
      AppFocuses.shutdown()
    }

    func menuWillOpen(_ menu: NSMenu) {
      isMenuOpen = true
      refreshStatusAndMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
      isMenuOpen = false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
      refreshStatusAndMenu()
    }

    func ensureStatusItem() {
      if statusItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        statusItem = item
        updateStatusBarAppearance(activity: activeActivity(), force: true)
      }
      startRefreshTimerIfNeeded()
    }

    func stopRefreshTimer() {
      refreshTimer?.invalidate()
      refreshTimer = nil
    }

    private func startRefreshTimerIfNeeded() {
      guard refreshTimer == nil else { return }
      let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.handleTick()
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      refreshTimer = timer
    }

    private func handleTick() {
      let activity = activeActivity()
      updateStatusBarAppearance(activity: activity, force: false)
      if isMenuOpen {
        rebuildMenu(activity: activity)
      }
    }

    func refreshStatusAndMenu() {
      let activity = activeActivity()
      updateStatusBarAppearance(activity: activity, force: false)
      rebuildMenu(activity: activity)
    }

    private func activeActivity() -> ActivityState? {
      guard let state = ActivityState.read(from: paths.activity), state.active else { return nil }
      let age = Date().timeIntervalSince1970 - state.updatedAt
      guard age <= 10.0 else { return nil }
      return state
    }

    private func updateStatusBarAppearance(activity: ActivityState?, force: Bool) {
      guard let button = statusItem?.button else { return }
      let isActive = activity != nil
      let appLabel = activity.flatMap { nonEmpty($0.appName) ?? nonEmpty($0.bundleId) }

      if !force && isActive == lastRenderedActive && appLabel == lastRenderedAppLabel {
        return
      }
      lastRenderedActive = isActive
      lastRenderedAppLabel = appLabel

      if isActive {
        let target = appLabel ?? "App"
        if let base = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "FreeSky Controlling")
          ?? NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: "FreeSky Controlling")
        {
          let config = NSImage.SymbolConfiguration(paletteColors: [NSColor.systemCyan])
          let tinted = base.withSymbolConfiguration(config) ?? base
          tinted.isTemplate = false
          button.image = tinted
        }
        button.title = " \(target)"
        button.imagePosition = .imageLeading
        button.toolTip = "FreeSky \(freeskyVersion) — Controlling: \(target) (Press Esc to abort)"
      } else {
        if let image = NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: "FreeSky")
          ?? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "FreeSky")
        {
          image.isTemplate = true
          button.image = image
          button.title = ""
        } else {
          button.title = "FreeSky"
        }
        button.toolTip = "FreeSky \(freeskyVersion) — Idle"
      }
    }

    private func executableCommand() -> String {
      let localBin = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/freesky").path
      if FileManager.default.isExecutableFile(atPath: localBin) { return localBin }
      let installed = "/Applications/FreeSky.app/Contents/MacOS/freesky"
      if FileManager.default.isExecutableFile(atPath: installed) { return installed }
      return Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "freesky"
    }

    private func rebuildMenu(activity: ActivityState? = nil) {
      let currentActivity = activity ?? activeActivity()
      menu.removeAllItems()

      // Header + live state
      let header = NSMenuItem(title: "FreeSky Computer Use v\(freeskyVersion)", action: nil, keyEquivalent: "")
      header.isEnabled = false
      menu.addItem(header)

      if let active = currentActivity {
        let appLabel = nonEmpty(active.appName) ?? nonEmpty(active.bundleId) ?? "App"
        let stateItem = NSMenuItem(title: "● Controlling: \(appLabel)", action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        let abortItem = NSMenuItem(
          title: "Abort Active Control (Esc)",
          action: #selector(abortActiveControl),
          keyEquivalent: ""
        )
        abortItem.target = self
        abortItem.isEnabled = true
        menu.addItem(abortItem)
      } else {
        let stateItem = NSMenuItem(title: "Status: Idle", action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)
      }

      menu.addItem(.separator())

      // Permissions
      let axGranted = AXIsProcessTrusted()
      let axLabel = axGranted
        ? "✓ Accessibility: Granted"
        : "⚠ Accessibility: Not Granted (Click to Grant)"
      let axItem = NSMenuItem(title: axLabel, action: #selector(requestAccessibility), keyEquivalent: "")
      axItem.target = self
      axItem.isEnabled = true
      menu.addItem(axItem)

      let srGranted = Capture.preflight()
      let srLabel = srGranted
        ? "✓ Screen Recording: Granted"
        : "⚠ Screen Recording: Not Granted (Click to Grant)"
      let srItem = NSMenuItem(title: srLabel, action: #selector(requestScreenRecording), keyEquivalent: "")
      srItem.target = self
      srItem.isEnabled = true
      menu.addItem(srItem)

      menu.addItem(.separator())

      // Live configuration toggles (saved immediately to config.json)
      let config = (try? AppConfig.load(paths)) ?? AppConfig()

      let isOpen = config.callers.mode.lowercased() == "open"
      let callerTitle = isOpen
        ? "Caller Access: Open (All Agents)"
        : "Caller Access: Allowlist (\(config.callers.allow.count) allowed)"
      let callerItem = NSMenuItem(title: callerTitle, action: #selector(toggleCallerAccess), keyEquivalent: "")
      callerItem.target = self
      callerItem.state = isOpen ? .on : .off
      callerItem.isEnabled = true
      menu.addItem(callerItem)

      let promptApproval = config.apps.approval.lowercased() == "prompt"
      let approvalTitle = promptApproval
        ? "Per-App Approval: Prompt Before Control"
        : "Per-App Approval: Off"
      let approvalItem = NSMenuItem(title: approvalTitle, action: #selector(toggleAppApproval), keyEquivalent: "")
      approvalItem.target = self
      approvalItem.state = promptApproval ? .on : .off
      approvalItem.isEnabled = true
      menu.addItem(approvalItem)

      let overlayOn = config.ui.visualIndicator
      let overlayItem = NSMenuItem(
        title: overlayOn ? "Target-Window Cursor Indicator: On" : "Target-Window Cursor Indicator: Off",
        action: #selector(toggleVisualOverlay),
        keyEquivalent: ""
      )
      overlayItem.target = self
      overlayItem.state = overlayOn ? .on : .off
      overlayItem.isEnabled = true
      menu.addItem(overlayItem)

      let escOn = config.ui.escToAbort
      let escItem = NSMenuItem(
        title: escOn ? "Esc Emergency Abort: On" : "Esc Emergency Abort: Off",
        action: #selector(toggleEscToAbort),
        keyEquivalent: ""
      )
      escItem.target = self
      escItem.state = escOn ? .on : .off
      escItem.isEnabled = true
      menu.addItem(escItem)

      menu.addItem(.separator())

      // Background worker status
      let alive = Worker.isSocketAlive(paths: paths)
      if !alive && embeddedWorkerStarted {
        embeddedWorkerStarted = false
      }
      let workerLabel: String
      if embeddedWorkerStarted && alive {
        workerLabel = "Background Worker: Running (embedded)"
      } else if alive {
        workerLabel = "Background Worker: Running (external)"
      } else {
        workerLabel = "Background Worker: Stopped"
      }
      let workerStatus = NSMenuItem(title: workerLabel, action: nil, keyEquivalent: "")
      workerStatus.isEnabled = false
      menu.addItem(workerStatus)

      let stopItem = NSMenuItem(title: "Stop Background Worker", action: #selector(stopWorker), keyEquivalent: "")
      stopItem.target = self
      stopItem.isEnabled = alive
      menu.addItem(stopItem)

      menu.addItem(.separator())

      // Utilities
      let recentlyCopied = copiedNoticeUntil.map { $0 > Date() } ?? false
      let copyItem = NSMenuItem(
        title: recentlyCopied ? "✓ Copied MCP Config JSON" : "Copy MCP Config JSON",
        action: #selector(copyMcpConfig),
        keyEquivalent: "c"
      )
      copyItem.target = self
      copyItem.isEnabled = true
      menu.addItem(copyItem)

      let openConfigItem = NSMenuItem(title: "Open Config File", action: #selector(openConfigFile), keyEquivalent: "")
      openConfigItem.target = self
      openConfigItem.isEnabled = true
      menu.addItem(openConfigItem)

      menu.addItem(.separator())

      let quitItem = NSMenuItem(title: "Quit FreeSky", action: #selector(quitApp), keyEquivalent: "q")
      quitItem.target = self
      quitItem.isEnabled = true
      menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func abortActiveControl() {
      SessionGuard.shared.abortNow()
      ControlOverlay.shared.hide()
      ActivityState.clear(at: paths.activity)
      refreshStatusAndMenu()
    }

    @objc private func requestAccessibility() {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
        NSWorkspace.shared.open(url)
      }
      refreshStatusAndMenu()
    }

    @objc private func requestScreenRecording() {
      _ = Capture.request()
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
      }
      refreshStatusAndMenu()
    }

    @objc private func toggleCallerAccess() {
      mutateConfig { config in
        config.callers.mode = config.callers.mode.lowercased() == "open" ? "allowlist" : "open"
      }
    }

    @objc private func toggleAppApproval() {
      mutateConfig { config in
        config.apps.approval = config.apps.approval.lowercased() == "prompt" ? "none" : "prompt"
      }
      AppApproval.clearSession()
    }

    @objc private func toggleVisualOverlay() {
      var enabled = true
      mutateConfig { config in
        config.ui.visualIndicator.toggle()
        enabled = config.ui.visualIndicator
      }
      if !enabled {
        ControlOverlay.shared.hide()
      }
    }

    @objc private func toggleEscToAbort() {
      mutateConfig { config in
        config.ui.escToAbort.toggle()
      }
    }

    private func mutateConfig(_ update: (inout AppConfig) -> Void) {
      var config = (try? AppConfig.load(paths)) ?? AppConfig()
      update(&config)
      try? AppConfig.write(config, to: paths.configFile)
      refreshStatusAndMenu()
    }

    @objc private func stopWorker() {
      if embeddedWorkerStarted {
        Worker.stopEmbedded()
        embeddedWorkerStarted = false
        refreshStatusAndMenu()
        return
      }
      Task { @MainActor in
        _ = try? await Worker.stop(paths: self.paths)
        self.refreshStatusAndMenu()
      }
    }

    @objc private func copyMcpConfig() {
      let snippet: [String: Any] = [
        "mcpServers": [
          "freesky": [
            "command": executableCommand(),
            "args": ["mcp"],
          ]
        ]
      ]
      let text = String(decoding: Json.render(snippet, pretty: true), as: UTF8.self)
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
      copiedNoticeUntil = Date().addingTimeInterval(3)
      refreshStatusAndMenu()
    }

    @objc private func openConfigFile() {
      _ = try? AppConfig.load(paths)
      NSWorkspace.shared.open(paths.configFile)
    }

    @objc private func quitApp() {
      stopRefreshTimer()
      if embeddedWorkerStarted {
        Worker.stopEmbedded()
        embeddedWorkerStarted = false
      }
      ControlOverlay.shared.hide()
      AppFocuses.shutdown()
      NSApp.terminate(nil)
    }
  }
}
