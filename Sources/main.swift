import Darwin
import Foundation

// Bound Accessibility messaging timeouts process-wide so hung apps cannot stall @MainActor for 6s.
Ax.configureTimeouts()

// A peer that closes a socket must end in an error, not in the death of this process.
signal(SIGPIPE, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

// LaunchServices passes `-psn_*` or starts the app with launchd (ppid 1) and no CLI arguments.
// Detect GUI MenuBar launches synchronously on the main thread BEFORE entering `Task` so AppKit
// runs directly on the main thread and `MenuBarApp` handles SIGTERM/SIGINT cleanly.
// Headless CLI commands and `freesky mcp` NEVER touch `NSApplication.shared`, so they never
// register with LaunchServices and `open -a /Applications/FreeSky.app` never fails with -600.
let rawArguments = Array(CommandLine.arguments.dropFirst())
let hasPSN = rawArguments.contains { $0.hasPrefix("-psn_") }
let cliArguments = rawArguments.filter { !$0.hasPrefix("-psn_") }
let isGuiLaunch = (cliArguments.isEmpty && (hasPSN || getppid() == 1))
  || (cliArguments.first == "ui" && !cliArguments.contains("--help") && !cliArguments.contains("-h"))

if isGuiLaunch {
  MainActor.assumeIsolated { MenuBarApp.run(paths: Paths.current()) }
}

// Install signal sources on a dedicated background serial queue (NOT `.main`, which can be blocked)
// so non-GUI CLI / `mcp` / `serve` processes always clean up and exit promptly on SIGTERM/SIGINT.
let signalQueue = DispatchQueue(label: "io.freesky.signal")
func makeSignalSource(_ sig: Int32) -> DispatchSourceSignal {
  let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
  source.setEventHandler {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        Worker.cleanupOnSignal()
        AppFocuses.shutdown()
      }
      done.signal()
    }
    if done.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
      _exit(128 + sig)
    }
    exit(128 + sig)
  }
  source.resume()
  return source
}
let sigtermSource = makeSignalSource(SIGTERM)
let sigintSource = makeSignalSource(SIGINT)

// Fallback cleanup if exit() is called unexpectedly on the main thread.
atexit {
  if Thread.isMainThread { MainActor.assumeIsolated { AppFocuses.releaseAll() } }
}

// Every command runs on the main actor so AppKit, Accessibility and
// ScreenCaptureKit calls share one queue, like REA's native UI helper.
Task { @MainActor in
  let status = await FreeSky.run(arguments: cliArguments)
  AppFocuses.shutdown()
  exit(status)
}
// The main run loop, not dispatchMain(): it also serves the main actor's jobs, and it is what
// keeps AppKit's view of the session current. Without it a long-lived freesky (the detached
// instance, an MCP server) never learns which apps started or quit after it did.
RunLoop.main.run()
