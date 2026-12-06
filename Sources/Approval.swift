import AppKit
import Foundation

/// Interactive per-app approval gate when `config.apps.approval == "prompt"`.
@MainActor
enum AppApproval {
  private static var sessionAllowed: Set<String> = []

  /// Verifies that the target app is approved for Computer Use control, prompting via `NSAlert`
  /// when `config.apps.approval == "prompt"` and the app has not yet been approved.
  static func check(bundleId: String?, appName: String, config: AppConfig, paths: Paths) throws {
    guard config.apps.approval.lowercased() == "prompt" else { return }

    let key = (bundleId?.isEmpty == false ? bundleId! : appName).lowercased()
    if sessionAllowed.contains(key) { return }
    if config.apps.approved.contains(where: { $0.lowercased() == key || Match.bundle($0, [bundleId, appName]) }) { return }
    if config.apps.allow.contains(where: { $0.lowercased() == key || Match.bundle($0, [bundleId, appName]) }) { return }

    guard NSApp != nil else {
      throw FreeSkyError(
        .appApprovalDenied,
        "Per-app approval is enabled for '\(appName)', but no GUI session is available to prompt. Approve via FreeSky.app or run `freesky apps approval none`."
      )
    }

    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "Allow FreeSky to control \(appName)?"
    alert.informativeText = "An AI agent requested Computer Use access to \(appName) (\(bundleId ?? "unknown bundle"))."
    alert.addButton(withTitle: "Allow This Session")
    alert.addButton(withTitle: "Always Allow")
    alert.addButton(withTitle: "Deny")
    alert.window.level = .floating

    NSApp.activate(ignoringOtherApps: true)
    let response = alert.runModal()

    switch response {
    case .alertFirstButtonReturn:
      sessionAllowed.insert(key)
    case .alertSecondButtonReturn:
      sessionAllowed.insert(key)
      var updated = (try? AppConfig.load(paths)) ?? config
      if !updated.apps.approved.contains(where: { $0.lowercased() == key }) {
        updated.apps.approved.append(key)
      }
      try? AppConfig.write(updated, to: paths.configFile)
    default:
      throw FreeSkyError(.appApprovalDenied, "User denied Computer Use access to \(appName).")
    }
  }

  /// Clears all in-memory "Allow This Session" grants.
  static func clearSession() {
    sessionAllowed.removeAll()
  }
}
