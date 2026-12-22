// Paper Links: a plain click on a Paper file link in an allowed app opens the
// Paper app instead of the browser. Every other click passes through untouched.
// Listens to the left mouse button only. No keyboard, network, logging or files.

import AppKit
import ApplicationServices

let allowedApps: Set<String> = ["com.anthropic.claudefordesktop"]
let paperID = "com.todesktop.2601167vjw8xe"
let maxParents = 8
let axTimeout: Float = 0.05
/// Upper bound for a whole lookup; one slow answer can add axTimeout on top.
let lookupBudget: TimeInterval = 0.1
let stillDistance: CGFloat = 3

// MARK: - Rules (pure, covered by --self-test)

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

/// Clicks with a modifier key keep their normal meaning.
func isPlainClick(_ flags: CGEventFlags) -> Bool {
    flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
}

/// A mouse down that was held back, waiting for its mouse up.
struct HeldClick {
    let original: URL
    let paper: URL
    let point: CGPoint
    let clickCount: Int64

    init?(url: URL?, flags: CGEventFlags, point: CGPoint, clickCount: Int64) {
        guard isPlainClick(flags), let url, let paper = paperLink(for: url) else { return nil }
        self.original = url
        self.paper = paper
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
        ("extra path part", "https://app.paper.design/file/01ABC/Pa1/more", nil),
        ("encoded characters", "https://app.paper.design/file/01ABC%2FPa1", nil),
    ]
    for test in links {
        let result = URL(string: test.input).flatMap(paperLink)?.absoluteString
        check("link: \(test.name) -> \(result ?? "untouched")", result == test.expected)
    }

    let file = URL(string: "https://app.paper.design/file/01ABC/Pa1")!
    let otherFile = URL(string: "https://app.paper.design/file/02DEF")!
    let web = URL(string: "https://example.com/")!
    let start = CGPoint(x: 100, y: 100), far = CGPoint(x: 160, y: 100)
    func hold(_ url: URL?, _ flags: CGEventFlags = [], count: Int64 = 1) -> HeldClick? {
        HeldClick(url: url, flags: flags, point: start, clickCount: count)
    }

    check("click: Paper link is held", hold(file)?.paper.absoluteString == "paper://file/01ABC/Pa1")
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
    let deadline = Date(timeIntervalSinceNow: lookupBudget)
    var found: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
        AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &found) == .success,
        var element = found else { return nil }

    let names = [kAXRoleAttribute, kAXURLAttribute, kAXParentAttribute] as CFArray
    for _ in 0...maxParents {
        guard Date() < deadline else { return nil }
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &result) == .success,
              let values = result as? [AnyObject], values.count == 3 else { return nil }
        if values[0] as? String == "AXLink" { return values[1] as? URL }
        guard CFGetTypeID(values[2]) == AXUIElementGetTypeID() else { return nil }
        element = values[2] as! AXUIElement
    }
    return nil
}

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
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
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
            guard isPlainClick(event.flags), let pid = allowedAppPID(at: event.location),
                  let click = HeldClick(
                      url: linkURL(at: event.location, in: pid), flags: event.flags,
                      point: event.location,
                      clickCount: event.getIntegerValueField(.mouseEventClickState)),
                  workspace.urlForApplication(withBundleIdentifier: paperID) != nil
            else { return false }
            held = click
            return true

        case .leftMouseUp:
            guard let click = held else { return false }
            held = nil
            let opens = click.opens(at: event.location) { point in
                allowedAppPID(at: point).flatMap { linkURL(at: point, in: $0) }
            }
            if opens { DispatchQueue.main.async { self.open(click) } }
            return true

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            held = nil
            // Without the permission, turning the tap back on could block clicks.
            guard AXIsProcessTrusted(), let tap else { exit(0) }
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
        guard let paper = workspace.urlForApplication(withBundleIdentifier: paperID) else {
            workspace.open(click.original)
            return
        }
        workspace.open([click.paper], withApplicationAt: paper, configuration: .init()) { _, error in
            // The click was held back, so fall back to the default browser.
            if error != nil { NSWorkspace.shared.open(click.original) }
        }
    }

    // MARK: Read-only check

    /// Looks up every visible link in the allowed apps exactly as a click would.
    /// Prints counts only.
    func probe() {
        for app in workspace.runningApplications where allowedApps.contains(app.bundleIdentifier ?? "") {
            let pid = app.processIdentifier
            wakeElementTree(of: pid)
            Thread.sleep(forTimeInterval: 1)
            var queue = [AXUIElementCreateApplication(pid)], index = 0
            var links = 0, https = 0, paperLinks = 0, tested = 0, matched = 0, slowest = 0.0
            while index < queue.count, index < 20_000 {
                let element = queue[index]
                index += 1
                queue += attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                guard attribute(element, kAXRoleAttribute) as? String == "AXLink" else { continue }
                links += 1
                guard let url = attribute(element, kAXURLAttribute) as? URL else { continue }
                if url.scheme == "https", url.host != nil { https += 1 }
                if paperLink(for: url) != nil { paperLinks += 1 }
                guard let frame = attribute(element, "AXFrame") else { continue }
                var rect = CGRect.zero
                AXValueGetValue(frame as! AXValue, .cgRect, &rect)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                guard !rect.isEmpty, let owner = allowedAppPID(at: center) else { continue }
                let begin = Date()
                let hit = linkURL(at: center, in: owner)
                slowest = max(slowest, Date().timeIntervalSince(begin))
                tested += 1
                if hit == url { matched += 1 }
            }
            print("links: \(links), full https address: \(https), Paper file links: \(paperLinks)")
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

guard AXIsProcessTrusted() else {
    let message = "Paper Links needs the Accessibility permission"
    let detail = "Turn on Paper Links in System Settings > Privacy & Security > Accessibility, "
        + "then open it again. Until then it does nothing."
    print("\(message). \(detail)")
    if !arguments.contains("--quiet") {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        app.activate()
        alert.runModal()
    }
    exit(0)
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axTimeout)
let catcher = ClickCatcher()

if arguments.contains("--probe") {
    catcher.probe()
    exit(0)
}

let me = NSRunningApplication.current
if NSRunningApplication.runningApplications(withBundleIdentifier: me.bundleIdentifier ?? "")
    .contains(where: { $0.processIdentifier != me.processIdentifier }) {
    print("Paper Links is already running.")
    exit(0)
}

// Keeps macOS from slowing this app down in the background, which would delay clicks.
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Watching for clicks")

let activation = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
    let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    MainActor.assumeIsolated { ClickCatcher.wake(running) }
}

// Quit as soon as the permission is taken away.
let permission = DistributedNotificationCenter.default().addObserver(
    forName: .init("com.apple.accessibility.api"), object: nil, queue: .main) { _ in
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        MainActor.assumeIsolated {
            if !AXIsProcessTrusted() {
                catcher.stop()
                exit(0)
            }
        }
    }
}

guard catcher.start() else {
    print("macOS did not allow Paper Links to watch for clicks.")
    exit(0)
}
ClickCatcher.wake(NSWorkspace.shared.frontmostApplication)
app.run()
