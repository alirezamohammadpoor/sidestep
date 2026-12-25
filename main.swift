// Sidestep: a plain click on a link that belongs to a desktop app (Paper,
// Linear, Spotify, Discord) in an allowed app opens that app instead of the
// browser. Every other click passes through untouched.
// Listens to the left mouse button only. No keyboard, network, logging or files.

import AppKit
import os
import SwiftUI
import ApplicationServices

let allowedApps: Set<String> = [
    "com.anthropic.claudefordesktop",   // Claude: measured, 1 to 10 ms
    "com.tinyspeck.slackmacgap",        // Slack: measured, 8 ms
    "com.linear",                       // Linear: measured, 8 ms
    "com.todesktop.250714ze0s6yf",      // Scape: measured, 8 ms
    "notion.id",                        // Notion: same engine as the above, not measured yet
    "com.apple.Notes",                  // Notes: native text, measured in TextEdit only
    "com.apple.mail",                   // Mail: not measured yet
    "company.thebrowser.dia",           // Dia: only links on a page of another site
]

/// Browsers. Here a link is taken only when the page it sits on belongs to
/// another site, so the sites' own web versions keep working by clicking.
let browserApps: Set<String> = ["company.thebrowser.dia"]

/// The element the last lookup started from. For `pageHost`.
nonisolated(unsafe) var lastHit: AXUIElement?

/// The host of the page an element sits on: the outermost web area above it,
/// so a frame embedded in a page counts as that page.
func pageHost(of element: AXUIElement) -> String? {
    var host: String?
    var current = element
    for _ in 0..<120 {
        if attribute(current, kAXRoleAttribute) as? String == "AXWebArea",
           let url = attribute(current, kAXURLAttribute) as? URL, let found = url.host {
            host = found
        }
        guard let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        current = parent as! AXUIElement
    }
    return host
}

/// Whether two hosts are the same site, by their last two labels.
func sameSite(_ a: String, _ b: String) -> Bool {
    func site(_ host: String) -> String { host.lowercased().split(separator: ".").suffix(2).joined(separator: ".") }
    return site(a) == site(b)
}
let maxParents = 8
/// How far below the element at the pointer a link is looked for.
let maxDepthBelow = 48
let axTimeout: Float = 0.05
/// Upper bound for a whole lookup; one slow answer can add axTimeout on top.
let lookupBudget: TimeInterval = 0.1
let stillDistance: CGFloat = 3
/// How long the pointer rests before the link under it is asked for ahead of the click.
let restTime: TimeInterval = 0.04

// MARK: - Rules (pure, covered by --self-test)

/// One desktop app and the web links it takes over.
struct Rule: Sendable {
    let app: String
    let appID: String
    let host: String
    /// The app link for a percent-encoded path on `host`, or nil to leave it alone.
    let convert: @Sendable (String) -> String?
}

/// Only path shapes each app is known to open. Query and fragment are dropped.
let rules: [Rule] = [
    Rule(app: "Paper", appID: "com.todesktop.2601167vjw8xe", host: "app.paper.design") { path in
        // File, then optionally a page, then optionally a layer on that page.
        guard let m = path.wholeMatch(of: /\/file\/([A-Za-z0-9]+)((?:\/[A-Za-z0-9_-]+){0,2})\/?/) else { return nil }
        return "paper://file/\(m.1)\(m.2)"
    },
    // Page kinds from linear.app's own app-association file.
    Rule(app: "Linear", appID: "com.linear", host: "linear.app") { path in
        guard let m = path.wholeMatch(
            of: /\/([A-Za-z0-9-]+)\/(issue|team|my-issues|project|view|initiative|document|inbox)((?:\/[A-Za-z0-9._~-]+)*)\/?/)
        else { return nil }
        return "linear://\(m.1)/\(m.2)\(m.3)"
    },
    Rule(app: "Spotify", appID: "com.spotify.client", host: "open.spotify.com") { path in
        guard let m = path.wholeMatch(
            of: /(?:\/intl-[a-z]{2})?\/(track|album|artist|playlist|episode|show)\/([A-Za-z0-9]+)\/?/)
        else { return nil }
        return "spotify:\(m.1):\(m.2)"
    },
    Rule(app: "Discord", appID: "com.hnc.Discord", host: "discord.com") { path in
        guard let m = path.wholeMatch(of: /\/channels\/(@me|[0-9]+)((?:\/[0-9]+){1,2})\/?/) else { return nil }
        return "discord://-/channels/\(m.1)\(m.2)"
    },
]

/// The app link for a web link and the app that takes it, or nil for anything else.
func appLink(for url: URL) -> (link: URL, appID: String)? {
    directLink(for: url) ?? unwrapped(url).flatMap(directLink(for:))
}

/// The names sites use for the real address in an "you are leaving" link,
/// such as youtube.com/redirect?q= or google.com/url?q=. Sign-in names such as
/// `continue` and `redirect_uri` are left out on purpose.
let wrapperNames: Set<String> = ["q", "url", "u", "to", "target", "dest", "destination", "href", "link"]

/// The address a redirect link carries, when another site wraps it.
func unwrapped(_ url: URL) -> URL? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          parts.scheme?.lowercased() == "https", let host = parts.host else { return nil }
    for item in parts.queryItems ?? [] where wrapperNames.contains(item.name.lowercased()) {
        if let value = item.value, let inner = URL(string: value), let innerHost = inner.host,
           !sameSite(host, innerHost) {
            return inner
        }
    }
    return nil
}

func directLink(for url: URL) -> (link: URL, appID: String)? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
          parts.port == nil, parts.user == nil, parts.password == nil,
          let rule = rules.first(where: { $0.host == host }),
          let link = rule.convert(parts.percentEncodedPath).flatMap(URL.init(string:))
    else { return nil }
    return (link, rule.appID)
}

/// Clicks with a modifier key keep their normal meaning.
func isPlainClick(_ flags: CGEventFlags) -> Bool {
    flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
}

/// A mouse down that was held back, waiting for its mouse up.
struct HeldClick {
    let original: URL
    let link: URL
    let appID: String
    let point: CGPoint
    let clickCount: Int64

    init?(url: URL?, flags: CGEventFlags, point: CGPoint, clickCount: Int64) {
        guard isPlainClick(flags), let url, let target = appLink(for: url) else { return nil }
        self.original = url
        self.link = target.link
        self.appID = target.appID
        self.point = point
        self.clickCount = clickCount
    }

    /// True when the button came up on the same link. The second half of a
    /// double click never opens the file again.
    func opens(at up: CGPoint, linkAt: (CGPoint) -> URL?) -> Bool {
        guard clickCount <= 1 else { return false }
        if hypot(up.x - point.x, up.y - point.y) <= stillDistance { return true }
        return linkAt(up) == original
    }
}

// MARK: - Self-test

func runSelfTest() -> Never {
    var failures = 0, total = 0
    func check(_ name: String, _ passed: Bool) {
        total += 1
        if !passed { failures += 1 }
        print("\(passed ? "ok  " : "FAIL") \(name)")
    }

    let links: [(name: String, input: String, expected: String?)] = [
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
        ("file, page and layer", "https://app.paper.design/file/01ABC/Pa1/a1Z", "paper://file/01ABC/Pa1/a1Z"),
        ("too many path parts", "https://app.paper.design/file/01ABC/Pa1/a1Z/more", nil),
        ("encoded characters", "https://app.paper.design/file/01ABC%2FPa1", nil),
        ("linear issue", "https://linear.app/acme/issue/ALI-19/some-title", "linear://acme/issue/ALI-19/some-title"),
        ("linear issue, short", "https://linear.app/acme/issue/ALI-19", "linear://acme/issue/ALI-19"),
        ("linear project", "https://linear.app/acme/project/demo-1a2b/overview", "linear://acme/project/demo-1a2b/overview"),
        ("linear query dropped", "https://linear.app/acme/issue/ALI-19?x=1", "linear://acme/issue/ALI-19"),
        ("linear home page", "https://linear.app/", nil),
        ("linear marketing", "https://linear.app/docs/conceptual-model", nil),
        ("linear settings", "https://linear.app/acme/settings/account", nil),
        ("linear login", "https://linear.app/login", nil),
        ("linear lookalike", "https://linear.app.example.com/acme/issue/ALI-19", nil),
        ("linear http", "http://linear.app/acme/issue/ALI-19", nil),
        ("spotify track", "https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC?si=abc", "spotify:track:4uLU6hMCjMI75M1A2tKUQC"),
        ("spotify localized", "https://open.spotify.com/intl-sv/album/1DFixLWuPkv3KT3TnV35m3", "spotify:album:1DFixLWuPkv3KT3TnV35m3"),
        ("spotify home", "https://open.spotify.com/", nil),
        ("spotify other host", "https://spotify.com/track/4uLU6hMCjMI75M1A2tKUQC", nil),
        ("discord channel", "https://discord.com/channels/123/456", "discord://-/channels/123/456"),
        ("discord message", "https://discord.com/channels/123/456/789", "discord://-/channels/123/456/789"),
        ("discord direct message", "https://discord.com/channels/@me/456", "discord://-/channels/@me/456"),
        ("discord invite", "https://discord.com/invite/abc", nil),
    ]
    for test in links {
        let result = URL(string: test.input).flatMap { appLink(for: $0)?.link }?.absoluteString
        check("link: \(test.name) -> \(result ?? "untouched")", result == test.expected)
    }

    let file = URL(string: "https://app.paper.design/file/01ABC/Pa1")!
    let otherFile = URL(string: "https://app.paper.design/file/02DEF")!
    let web = URL(string: "https://example.com/")!
    let start = CGPoint(x: 100, y: 100), far = CGPoint(x: 160, y: 100)
    func hold(_ url: URL?, _ flags: CGEventFlags = [], count: Int64 = 1) -> HeldClick? {
        HeldClick(url: url, flags: flags, point: start, clickCount: count)
    }

    check("click: Paper link is held", hold(file)?.link.absoluteString == "paper://file/01ABC/Pa1")
    check("click: ordinary link passes", hold(web) == nil)
    check("click: no link passes", hold(nil) == nil)
    for (name, flag) in [("cmd", CGEventFlags.maskCommand), ("ctrl", .maskControl),
                         ("option", .maskAlternate), ("shift", .maskShift)] {
        check("click: \(name) passes", hold(file, flag) == nil)
    }
    check("click: cmd+shift passes", hold(file, [.maskCommand, .maskShift]) == nil)
    check("click: caps lock is ignored", hold(file, .maskAlphaShift) != nil)

    let click = hold(file)!
    check("release: in place opens", click.opens(at: start) { _ in nil })
    check("release: moved, same link opens", click.opens(at: far) { _ in file })
    check("release: moved off the link does nothing", !click.opens(at: far) { _ in nil })
    check("release: moved to another link does nothing", !click.opens(at: far) { _ in otherFile })
    check("release: second click of a double click does nothing",
          !hold(file, count: 2)!.opens(at: start) { _ in file })

    for (a, b, want) in [("open.spotify.com", "accounts.spotify.com", true), ("www.google.com", "open.spotify.com", false),
                         ("linear.app", "LINEAR.app", true), ("mail.google.com", "app.paper.design", false)] {
        total += 1
        if sameSite(a, b) != want { failures += 1; print("FAIL same site \(a) \(b)") }
    }
    for (name, address, want) in [
        ("youtube redirect", "https://www.youtube.com/redirect?event=video_description&redir_token=abc&q=https%3A%2F%2Fopen.spotify.com%2Fartist%2F1OF4A1WutbBWQDnkFm9psJ&v=xyz", "spotify:artist:1OF4A1WutbBWQDnkFm9psJ"),
        ("google redirect", "https://www.google.com/url?sa=t&url=https%3A%2F%2Flinear.app%2Facme%2Fissue%2FABC-1%2Ftitle", "linear://acme/issue/ABC-1/title"),
        ("sign-in continue is not a wrapper", "https://example.com/login?continue=https%3A%2F%2Fopen.spotify.com%2Ftrack%2F4uLU6hMCjMI75M1A2tKUQC", nil as String?),
        ("same-site wrapper", "https://accounts.spotify.com/x?url=https%3A%2F%2Fopen.spotify.com%2Ftrack%2F4uLU6hMCjMI75M1A2tKUQC", nil),
        ("wrapped ordinary", "https://www.youtube.com/redirect?q=https%3A%2F%2Fexample.com%2F", nil),
    ] {
        total += 1
        let got = appLink(for: URL(string: address)!)?.link.absoluteString
        if got != want { failures += 1; print("FAIL \(name): \(got ?? "nil")") }
    }
    print("\(total - failures)/\(total) passed")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - Reading the link under the pointer

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

/// The address of the link at a point (top-left origin) in one app, or nil on
/// any error or timeout. Only link elements count: the page has an address too.
func linkURL(at point: CGPoint, in pid: pid_t) -> URL? {
    if let url = linkOnce(at: point, in: pid) { return url }
    // Right after a scroll the app can answer with a whole area and an outdated
    // layout below it. Asking makes it refresh, so a short wait and a second ask
    // gets the real element. Only done when the first answer was that coarse.
    guard coarseAnswer else { return nil }
    let firstNote = lookupNote
    Thread.sleep(forTimeInterval: secondAskDelay)
    if let url = linkOnce(at: point, in: pid) {
        lookupNote += ", on the second ask"
        return url
    }
    lookupNote = firstNote + "; second ask: " + lookupNote.prefix(40)
    return nil
}

/// Whether the last answer was an area far bigger than a link. For the second ask.
nonisolated(unsafe) var coarseAnswer = false
let secondAskDelay: TimeInterval = 0.03

func linkOnce(at point: CGPoint, in pid: pid_t) -> URL? {
    let deadline = Date(timeIntervalSinceNow: lookupBudget)
    searchDepth = 0
    coarseAnswer = false
    var found: AXUIElement?
    let hit = AXUIElementCopyElementAtPosition(
        AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &found)
    guard hit == .success, var element = found else {
        lookupNote = "no element at pointer (AX error \(hit.rawValue))"
        return nil
    }
    let first = element
    lastHit = first
    if let frame = attribute(first, "AXFrame") {
        var rect = CGRect.zero
        AXValueGetValue(frame as! AXValue, .cgRect, &rect)
        coarseAnswer = rect.width > 300 && rect.height > 100
    }

    let names = [kAXRoleAttribute, kAXURLAttribute, kAXParentAttribute] as CFArray
    var trail: [String] = []
    if debugLog != nil, let classes = attribute(element, "AXDOMClassList") as? [String] {
        trail.append("[" + classes.prefix(6).joined(separator: " ") + "]")
    }
    for _ in 0...maxParents {
        guard Date() < deadline else {
            lookupNote = "ran out of time"
            return nil
        }
        var result: CFArray?
        let read = AXUIElementCopyMultipleAttributeValues(element, names, [], &result)
        guard read == .success, let values = result as? [AnyObject], values.count == 3 else {
            lookupNote = "could not read element (AX error \(read.rawValue))"
            return nil
        }
        var step = (values[0] as? String ?? "?").replacingOccurrences(of: "AX", with: "")
        if debugLog != nil, trail.count < 6 {
            // Class names and sub-role only, never text or addresses.
            if let sub = attribute(element, kAXSubroleAttribute) as? String { step += "/" + sub.replacingOccurrences(of: "AX", with: "") }
            if let classes = attribute(element, "AXDOMClassList") as? [String], !classes.isEmpty {
                step += "[" + classes.prefix(3).joined(separator: " ") + "]"
            }
        }
        trail.append(step)
        if values[0] as? String == "AXLink" {
            lookupNote = values[1] is URL ? "link" : "link without address"
            return values[1] as? URL
        }
        // Some links are drawn as a button or a plain group that still carries an address.
        if let url = values[1] as? URL, values[0] as? String != "AXWebArea" {
            lookupNote = "address on a \(values[0] as? String ?? "?")"
            return url
        }
        // The page itself, or the end of the parents: search below from here.
        if values[0] as? String == "AXWebArea" || CFGetTypeID(values[2]) != AXUIElementGetTypeID() { break }
        element = values[2] as! AXUIElement
    }
    // A message that was just drawn can answer with its whole row instead of
    // the link inside it, so look down from the row as well.
    // In a list the answer can even be the text beside the link, so the search
    // starts from the highest parent reached. Only branches under the pointer are followed.
    if let url = linkBelow(first, at: point, deadline: deadline) ?? linkBelow(element, at: point, deadline: deadline) {
        lookupNote = "link, found by searching under the pointer"
        return url
    }
    lookupNote = (Date() >= deadline ? "ran out of time searching: " : "no link within \(maxParents) parents (searched \(searchDepth) deep): ")
        + trail.joined(separator: ">")
    return nil
}

/// Follows only the children whose frame holds the point, down to a link.
func linkBelow(_ start: AXUIElement, at point: CGPoint, deadline: Date) -> URL? {
    let names = [kAXRoleAttribute, kAXURLAttribute, "AXFrame" as CFString] as CFArray
    var level = [start]
    for depth in 0..<maxDepthBelow {
        searchDepth = max(searchDepth, depth)
        var next: [AXUIElement] = []
        for parent in level {
            for child in attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                guard Date() < deadline else { return nil }
                var result: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(child, names, [], &result) == .success,
                      let values = result as? [AnyObject], values.count == 3,
                      CFGetTypeID(values[2]) == AXValueGetTypeID() else { continue }
                var frame = CGRect.zero
                guard AXValueGetValue(values[2] as! AXValue, .cgRect, &frame), frame.contains(point) else { continue }
                if let url = values[1] as? URL, values[0] as? String != "AXWebArea" { return url }
                next.append(child)
            }
        }
        if next.isEmpty { return nil }
        level = next
    }
    return nil
}

/// A link the rules did not take, described without its address: the host only
/// when it belongs to a known app's site, and the path as part lengths.
func shape(of url: URL) -> String {
    let host = url.host?.lowercased() ?? ""
    let sites = ["paper.design", "linear.app", "spotify.com", "discord.com"]
    guard sites.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
        let wrapped = sites.first { url.absoluteString.lowercased().contains($0) }
        return "ordinary link" + (wrapped.map { ", wraps a \($0) address" } ?? "")
    }
    let parts = url.path.split(separator: "/").enumerated().map { $0.offset == 0 ? String($0.element) : "<\($0.element.count)>" }
    return "not taken: \(url.scheme ?? "?")://\(host)/\(parts.joined(separator: "/"))"
        + (url.port != nil ? ", has port" : "") + (url.query != nil ? ", has query" : "")
}

/// How deep the last search below went. For the debug log.
nonisolated(unsafe) var searchDepth = 0

/// Why the last lookup ended as it did. Never holds an address.
nonisolated(unsafe) var lookupNote = ""

/// Off unless `defaults write com.alirezamohammadpoor.sidestep debug -bool YES`.
/// Writes reasons and timings to the system log, never addresses.
let debugLog: Logger? = UserDefaults.standard.bool(forKey: "debug")
    ? Logger(subsystem: Bundle.main.bundleIdentifier ?? "sidestep", category: "clicks") : nil

/// Chromium builds its element tree only once something reads it. Reading down
/// to the web page makes it ready before the first click.
func wakeElementTree(of pid: pid_t) {
    var queue = [AXUIElementCreateApplication(pid)]
    var index = 0
    while index < queue.count, index < 300 {
        let element = queue[index]
        index += 1
        let role = attribute(element, kAXRoleAttribute) as? String
        if role == kAXMenuBarRole { continue }
        let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        if role == "AXWebArea" {
            children.forEach { _ = attribute($0, kAXChildrenAttribute) }
        } else {
            queue += children
        }
    }
}

// MARK: - Catching the click

@MainActor
final class ClickCatcher {
    private let workspace = NSWorkspace.shared
    private var tap: CFMachPort?
    private var held: HeldClick?
    /// Where each target app lives. Looked up once, and again if it was missing.
    private var appLocations: [String: URL] = [:]

    private func location(of appID: String) -> URL? {
        if let known = appLocations[appID], FileManager.default.fileExists(atPath: known.path) {
            return known
        }
        let found = workspace.urlForApplication(withBundleIdentifier: appID)
        appLocations[appID] = found
        return found
    }

    func start() -> Bool {
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                let catcher = Unmanaged<ClickCatcher>.fromOpaque(info!).takeUnretainedValue()
                nonisolated(unsafe) let event = event
                let swallow = MainActor.assumeIsolated { catcher.handle(type, event) }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        startPriming()
        return true
    }

    // MARK: Priming
    //
    // Chromium answers a position lookup from one cached result and refreshes it
    // only after being asked. Right after a scroll, or on a link not asked about
    // yet, the first answer is a whole row or the scroll area. So when the pointer
    // comes to rest, ask once ahead of time. The click then gets the fresh answer.

    private var primeTap: CFMachPort?
    private var lastMove = Date.distantPast
    private var lastPoint = CGPoint.zero
    private var primePending = false
    private let primeQueue = DispatchQueue(label: "prime", qos: .userInitiated)

    /// Listens only, so pointer movement is never held up.
    private func startPriming() {
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
            | CGEventMask(1 << CGEventType.scrollWheel.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, _, event, info in
                let catcher = Unmanaged<ClickCatcher>.fromOpaque(info!).takeUnretainedValue()
                let point = event.location
                MainActor.assumeIsolated { catcher.pointerMoved(to: point) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        primeTap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    private func pointerMoved(to point: CGPoint) {
        lastMove = Date()
        lastPoint = point
        guard !primePending else { return }
        primePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + restTime) { [weak self] in
            MainActor.assumeIsolated { self?.primeIfResting() }
        }
    }

    private func primeIfResting() {
        primePending = false
        let waited = Date().timeIntervalSince(lastMove)
        if waited < restTime * 0.8 {
            // Still moving: look again once it has been still for long enough.
            primePending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + restTime - waited) { [weak self] in
                MainActor.assumeIsolated { self?.primeIfResting() }
            }
            return
        }
        guard !Settings.shared.paused, let pid = allowedAppPID(at: lastPoint) else { return }
        let point = lastPoint
        // Twice: the app's own layout can lag a scroll by a few hundred ms.
        for delay in [0, 0.3] {
            primeQueue.asyncAfter(deadline: .now() + delay) {
                var found: AXUIElement?
                AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &found)
            }
        }
    }

    func stop() {
        held = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let primeTap { CGEvent.tapEnable(tap: primeTap, enable: false) }
    }

    /// Starts watching, or turns the watch back on after `stop`.
    func resume() -> Bool {
        guard let tap else { return start() }
        CGEvent.tapEnable(tap: tap, enable: true)
        if let primeTap { CGEvent.tapEnable(tap: primeTap, enable: true) }
        return true
    }

    static func wake(_ running: NSRunningApplication?) {
        guard let running, allowedApps.contains(running.bundleIdentifier ?? "") else { return }
        let pid = running.processIdentifier
        DispatchQueue.global(qos: .utility).async { wakeElementTree(of: pid) }
    }

    /// Returns true to hold the event back.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .leftMouseDown:
            held = nil
            guard !Settings.shared.paused, isPlainClick(event.flags),
                  let pid = allowedAppPID(at: event.location) else { return false }
            let began = Date()
            let url = linkURL(at: event.location, in: pid)
            let click = HeldClick(
                url: url, flags: event.flags, point: event.location,
                clickCount: event.getIntegerValueField(.mouseEventClickState))
            if let debugLog {
                let ms = Int(Date().timeIntervalSince(began) * 1000)
                let outcome = click != nil ? "held for its app (\(lookupNote))" : url.map(shape(of:)) ?? lookupNote
                debugLog.notice("click: \(outcome, privacy: .public), lookup \(ms) ms")
            }
            // In a browser, a link on a page of the same site stays in the browser.
            if click != nil, let url, let linkHost = (unwrapped(url) ?? url).host,
               browserApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "") {
                guard let page = lastHit.flatMap(pageHost(of:)), !sameSite(page, linkHost) else {
                    debugLog?.notice("click: left to the browser, page is the same site or unknown")
                    return false
                }
            }
            // A link to the app you are already in is that app's own business.
            guard let click, click.appID != workspace.frontmostApplication?.bundleIdentifier,
                  Settings.shared.takes(click.appID), location(of: click.appID) != nil else { return false }
            held = click
            return true

        case .leftMouseUp:
            guard let click = held else { return false }
            held = nil
            let opens = click.opens(at: event.location) { point in
                allowedAppPID(at: point).flatMap { linkURL(at: point, in: $0) }
            }
            if opens { open(click) }
            debugLog?.notice("release: \(opens ? "opening" : click.clickCount > 1 ? "skipped, double click" : "skipped, moved off the link", privacy: .public)")
            return true

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            held = nil
            // Without the permission, turning the tap back on could block clicks.
            guard AXIsProcessTrusted(), Settings.shared.watching, let tap else { return false }
            CGEvent.tapEnable(tap: tap, enable: true)
            return false

        default:
            return false
        }
    }

    /// The allowed app that would receive a click here. It must be in front
    /// already, because a click on a background window only brings it forward.
    private func allowedAppPID(at point: CGPoint) -> pid_t? {
        guard let front = workspace.frontmostApplication, let id = front.bundleIdentifier,
              allowedApps.contains(id), let screen = NSScreen.screens.first else { return nil }
        let number = NSWindow.windowNumber(
            at: NSPoint(x: point.x, y: screen.frame.maxY - point.y), belowWindowWithWindowNumber: 0)
        guard number > 0,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number))
                  as? [[CFString: Any]],
              info.first?[kCGWindowOwnerPID] as? pid_t == front.processIdentifier else { return nil }
        return front.processIdentifier
    }

    private func open(_ click: HeldClick) {
        guard let app = location(of: click.appID) else {
            workspace.open(click.original)
            return
        }
        let began = Date()
        workspace.open([click.link], withApplicationAt: app, configuration: .init()) { _, error in
            let ms = Int(Date().timeIntervalSince(began) * 1000)
            if let error = error as NSError? {
                debugLog?.notice("open: failed after \(ms) ms, \(error.domain, privacy: .public) \(error.code), sent to browser")
            } else {
                debugLog?.notice("open: app took it after \(ms) ms")
                DispatchQueue.main.async { MainActor.assumeIsolated { Settings.shared.countOne() } }
            }
            // The click was held back, so fall back to the default browser.
            if error != nil { NSWorkspace.shared.open(click.original) }
        }
    }

    // MARK: Read-only check

    /// Looks up every visible link in the allowed apps exactly as a click would.
    /// Prints counts only.
    /// `only` names one app to check even when it is not a watched app or in front.
    func probe(only: String? = nil) {
        let wanted = only.map { [$0] } ?? allowedApps
        for app in workspace.runningApplications where wanted.contains(app.bundleIdentifier ?? "") {
            let pid = app.processIdentifier
            var roles: [String: Int] = [:]
            wakeElementTree(of: pid)
            Thread.sleep(forTimeInterval: 1)
            var queue = [AXUIElementCreateApplication(pid)], index = 0
            var links = 0, https = 0, appLinks = 0, tested = 0, matched = 0, slowest = 0.0
            while index < queue.count, index < 20_000 {
                let element = queue[index]
                index += 1
                queue += attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                guard attribute(element, kAXRoleAttribute) as? String == "AXLink" else { continue }
                links += 1
                guard let url = attribute(element, kAXURLAttribute) as? URL else { continue }
                if url.scheme == "https", url.host != nil { https += 1 }
                if appLink(for: url) != nil { appLinks += 1 }
                guard let frame = attribute(element, "AXFrame") else { continue }
                var rect = CGRect.zero
                AXValueGetValue(frame as! AXValue, .cgRect, &rect)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                guard !rect.isEmpty, let owner = only != nil ? pid : allowedAppPID(at: center) else { continue }
                let begin = Date()
                let hit = linkURL(at: center, in: owner)
                slowest = max(slowest, Date().timeIntervalSince(begin))
                tested += 1
                if hit == url { matched += 1 } else { roles[lookupNote.prefix(40).description, default: 0] += 1 }
            }
            if only != nil { print("\(only!): \(index) elements; misses: \(roles)") }
            print("links: \(links), full https address: \(https), app links: \(appLinks)")
            print("looked up by position: \(tested), same address: \(matched),",
                  "slowest: \(Int(slowest * 1000)) ms")
        }
    }
}

// MARK: - Start

let arguments = CommandLine.arguments
if arguments.contains("--self-test") { runSelfTest() }

if arguments.contains("--request-access") {
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    print(AXIsProcessTrustedWithOptions(options) ? "Accessibility: allowed" : "Accessibility: asked macOS")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axTimeout)
let catcher = ClickCatcher()

if arguments.contains("--probe") {
    guard AXIsProcessTrusted() else {
        print("\(appName) needs the Accessibility permission first.")
        exit(0)
    }
    let flag = arguments.firstIndex(of: "--probe")!
    catcher.probe(only: arguments.count > flag + 1 ? arguments[flag + 1] : nil)
    exit(0)
}

// Draws the panel to a PNG without touching the menu bar. For design checks.
if let flag = arguments.firstIndex(of: "--snapshot"), arguments.count > flag + 1 {
    Updates.start()
    let settings = Settings.shared
    settings.trusted = !arguments.contains("--no-access")
    let view = PanelView(settings: settings, installed: Set(rules.map(\.appID).filter {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
    }), askForAccess: {})
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, arguments.contains("--dark") ? .dark : .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(1) }
    try? png.write(to: URL(fileURLWithPath: arguments[flag + 1]))
    exit(0)
}

let me = NSRunningApplication.current
if NSRunningApplication.runningApplications(withBundleIdentifier: me.bundleIdentifier ?? "")
    .contains(where: { $0.processIdentifier != me.processIdentifier }) {
    print("\(appName) is already running.")
    exit(0)
}

// Keeps macOS from slowing this app down in the background, which would delay clicks.
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Watching for clicks")

/// Watches for clicks while the permission is there, and stops the moment it is not.
@MainActor
func followPermission() {
    let trusted = AXIsProcessTrusted()
    if trusted == Settings.shared.trusted, trusted == Settings.shared.watching { return }
    Settings.shared.trusted = trusted
    if trusted {
        Settings.shared.watching = catcher.resume()
        if Settings.shared.watching { ClickCatcher.wake(NSWorkspace.shared.frontmostApplication) }
    } else {
        catcher.stop()
        Settings.shared.watching = false
    }
}

// Before the menu is built: the menu shows an update row only when updates are on.
Updates.start()
let menuBarItem = MenuBarItem {
    // Shows the macOS prompt once, then System Settings does the rest.
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
}

let activation = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
    let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    MainActor.assumeIsolated { if Settings.shared.watching { ClickCatcher.wake(running) } }
}

// The permission can be given or taken away while the app runs.
let permission = DistributedNotificationCenter.default().addObserver(
    forName: .init("com.apple.accessibility.api"), object: nil, queue: .main) { _ in
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { followPermission() } }
}
let permissionCheck = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    MainActor.assumeIsolated { followPermission() }
}

followPermission()
app.run()
