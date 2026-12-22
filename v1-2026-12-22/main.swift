// Paper Links: opens app.paper.design file links in the Paper app and passes
// every other link to Dia. No window, no network access, no logging.

import AppKit

let paperID = "com.todesktop.2601167vjw8xe"
let browserIDs = ["company.thebrowser.dia", "com.apple.Safari"]
let idleSeconds: TimeInterval = 60

// MARK: - Link matching

/// Returns the paper:// link for a Paper file link, or nil for anything else.
func paperLink(for url: URL) -> URL? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          parts.scheme?.lowercased() == "https",
          parts.host?.lowercased() == "app.paper.design",
          parts.port == nil, parts.user == nil, parts.password == nil,
          let match = parts.percentEncodedPath.wholeMatch(
              of: /\/file\/([A-Za-z0-9]+)(?:\/([A-Za-z0-9]+))?\/?/)
    else { return nil }

    var link = "paper://file/\(match.1)"
    if let page = match.2 { link += "/\(page)" }
    return URL(string: link)
}

// MARK: - Self-test

func runSelfTest() -> Never {
    let cases: [(name: String, input: String, expected: String?)] = [
        ("file with page", "https://app.paper.design/file/01ABC/Pa1", "paper://file/01ABC/Pa1"),
        ("file without page", "https://app.paper.design/file/01ABC", "paper://file/01ABC"),
        ("trailing slash", "https://app.paper.design/file/01ABC/Pa1/", "paper://file/01ABC/Pa1"),
        ("trailing slash, no page", "https://app.paper.design/file/01ABC/", "paper://file/01ABC"),
        ("query string", "https://app.paper.design/file/01ABC/Pa1?a=b", "paper://file/01ABC/Pa1"),
        ("fragment", "https://app.paper.design/file/01ABC#x", "paper://file/01ABC"),
        ("home page", "https://app.paper.design/", nil),
        ("docs", "https://paper.design/docs", nil),
        ("lookalike host", "https://app.paper.design.example.com/file/01ABC", nil),
        ("host as user name", "https://app.paper.design@example.com/file/01ABC", nil),
        ("http", "http://app.paper.design/file/01ABC/Pa1", nil),
        ("ordinary link", "https://example.com/file/01ABC", nil),
        ("extra path part", "https://app.paper.design/file/01ABC/Pa1/more", nil),
        ("encoded characters", "https://app.paper.design/file/01ABC%2FPa1", nil),
    ]
    var failures = 0
    for test in cases {
        let result = URL(string: test.input).flatMap(paperLink)?.absoluteString
        let passed = result == test.expected
        if !passed { failures += 1 }
        print("\(passed ? "ok  " : "FAIL") \(test.name) -> \(result ?? "browser")")
    }
    print("\(cases.count - failures)/\(cases.count) passed")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let workspace = NSWorkspace.shared
    private var idleTimer: Timer?
    private var pendingOpens = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        restartIdleTimer()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var browserURLs: [URL] = []
        for url in urls {
            if let link = paperLink(for: url) {
                openInPaper(link, original: url)
            } else {
                browserURLs.append(url)
            }
        }
        openInBrowser(browserURLs)
        restartIdleTimer()
    }

    private func openInPaper(_ link: URL, original: URL) {
        guard let paper = workspace.urlForApplication(withBundleIdentifier: paperID) else {
            openInBrowser([original])
            return
        }
        open([link], with: paper) { self.openInBrowser([original]) }
    }

    /// Always names the browser. Opening a web link through the system default
    /// would loop if this app were the default.
    private func openInBrowser(_ urls: [URL], candidates: [String] = browserIDs) {
        guard !urls.isEmpty, let id = candidates.first else { return }
        let rest = Array(candidates.dropFirst())
        guard let browser = workspace.urlForApplication(withBundleIdentifier: id) else {
            openInBrowser(urls, candidates: rest)
            return
        }
        open(urls, with: browser) { self.openInBrowser(urls, candidates: rest) }
    }

    private func open(_ urls: [URL], with app: URL, onFailure: @escaping @MainActor () -> Void) {
        pendingOpens += 1
        workspace.open(urls, withApplicationAt: app, configuration: .init()) { _, error in
            let failed = error != nil
            DispatchQueue.main.async {
                self.pendingOpens -= 1
                if failed { onFailure() }
            }
        }
    }

    private func restartIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = .scheduledTimer(withTimeInterval: idleSeconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                if self.pendingOpens > 0 {
                    self.restartIdleTimer()
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }
}

if CommandLine.arguments.contains("--self-test") { runSelfTest() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
