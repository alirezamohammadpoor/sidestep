// Quiet updates through Sparkle: checks in the background, installs on quit.
// Does nothing in a build without a feed address.

import Sparkle

@MainActor
enum Updates {
    private static var controller: SPUStandardUpdaterController?

    static func start() {
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }
}
