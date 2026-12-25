// Quiet updates through Sparkle: checks in the background, installs on quit.
// Does nothing in a build without a feed address.

import AppKit
import Sparkle

@MainActor
enum Updates {
    private static var controller: SPUStandardUpdaterController?

    static func start() {
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    static var available: Bool { controller != nil }

    /// Asked for from the menu: checks now, shows Sparkle's own window, and
    /// relaunches into the new version when one is installed.
    static func check() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }
}
