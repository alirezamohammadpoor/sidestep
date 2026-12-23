// Sidestep link audit. READ-ONLY: only Accessibility reads; no input events, nothing opened.
// Build:  swiftc -O -swift-version 5 audit.swift -o audit
// Run:    ./audit [--verbose] [--no-points]
// Prints counts, roles, class names, hosts and path shapes only. Never text or full addresses.

import AppKit
import ApplicationServices

let allowedApps: Set<String> = ["com.anthropic.claudefordesktop"]
let maxParents = 8
let maxDepthBelow = 12
let lookupBudget: TimeInterval = 0.1

// MARK: rules (copied from main.swift)

struct Rule { let app: String; let host: String; let convert: (String) -> String? }
let rules: [Rule] = [
    Rule(app: "Paper", host: "app.paper.design") { path in
        guard let m = path.wholeMatch(of: /\/file\/([A-Za-z0-9]+)((?:\/[A-Za-z0-9_-]+){0,2})\/?/) else { return nil }
        return "paper://file/\(m.1)\(m.2)"
    },
    Rule(app: "Linear", host: "linear.app") { path in
        guard let m = path.wholeMatch(
            of: /\/([A-Za-z0-9-]+)\/(issue|team|my-issues|project|view|initiative|document|inbox)((?:\/[A-Za-z0-9._~-]+)*)\/?/)
        else { return nil }
        return "linear://\(m.1)/\(m.2)\(m.3)"
    },
    Rule(app: "Spotify", host: "open.spotify.com") { path in
        guard let m = path.wholeMatch(
            of: /(?:\/intl-[a-z]{2})?\/(track|album|artist|playlist|episode|show)\/([A-Za-z0-9]+)\/?/)
        else { return nil }
        return "spotify:\(m.1):\(m.2)"
    },
    Rule(app: "Discord", host: "discord.com") { path in
        guard let m = path.wholeMatch(of: /\/channels\/(@me|[0-9]+)((?:\/[0-9]+){1,2})\/?/) else { return nil }
        return "discord://-/channels/\(m.1)\(m.2)"
    },
]
func appLink(for url: URL) -> URL? {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
          parts.port == nil, parts.user == nil, parts.password == nil,
          let rule = rules.first(where: { $0.host == host }),
          let link = rule.convert(parts.percentEncodedPath).flatMap(URL.init(string:))
    else { return nil }
    return link
}

// MARK: AX helpers

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func rect(_ v: AnyObject?) -> CGRect? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var r = CGRect.zero
    return AXValueGetValue(v as! AXValue, .cgRect, &r) ? r : nil
}
func short(_ role: String) -> String { role.replacingOccurrences(of: "AX", with: "") }

// MARK: the helper's lookup (copied from main.swift 9cee7d2; returns its evidence instead of logging)

struct Lookup {
    var url: URL?
    var note = ""
    var first: AXUIElement?
    var top: AXUIElement?
    var viaBelow = false
    var ms = 0.0
}

enum Variant { case current, fixed }

nonisolated(unsafe) var slowestAny = 0.0
func linkURL(at point: CGPoint, in pid: pid_t, variant: Variant = .current) -> Lookup {
    let began = Date()
    var out = lookupInner(at: point, in: pid, variant: variant)
    out.ms = Date().timeIntervalSince(began) * 1000
    slowestAny = max(slowestAny, out.ms)
    return out
}
func lookupInner(at point: CGPoint, in pid: pid_t, variant: Variant) -> Lookup {
    var out = Lookup()
    let deadline = Date(timeIntervalSinceNow: lookupBudget)
    var found: AXUIElement?
    let hit = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &found)
    guard hit == .success, var element = found else { out.note = "no element at pointer (AX error \(hit.rawValue))"; return out }
    let first = element
    out.first = first
    let names = [kAXRoleAttribute, kAXURLAttribute, kAXParentAttribute] as CFArray
    for _ in 0...maxParents {
        guard Date() < deadline else { out.note = "ran out of time (walking up)"; return out }
        var result: CFArray?
        let read = AXUIElementCopyMultipleAttributeValues(element, names, [], &result)
        guard read == .success, let values = result as? [AnyObject], values.count == 3 else {
            out.note = "could not read element (AX error \(read.rawValue))"; return out
        }
        if values[0] as? String == "AXLink" {
            out.note = values[1] is URL ? "link" : "link without address"
            out.url = values[1] as? URL
            if variant == .current || out.url != nil { return out }
        }
        if let url = values[1] as? URL, values[0] as? String != "AXWebArea" {
            out.note = "address on a \(values[0] as? String ?? "?")"; out.url = url; return out
        }
        // Fixed variant: never climb past the page; the search below starts there at most.
        if variant == .fixed, values[0] as? String == "AXWebArea" { break }
        guard CFGetTypeID(values[2]) == AXUIElementGetTypeID() else {
            if variant == .fixed { break }
            out.note = "no link here (\(values[0] as? String ?? "?"))"; return out
        }
        element = values[2] as! AXUIElement
    }
    out.top = element
    if let url = linkBelow(first, at: point, deadline: deadline, variant: variant)
        ?? linkBelow(element, at: point, deadline: deadline, variant: variant) {
        out.note = "link, found by searching under the pointer"; out.url = url; out.viaBelow = true
        return out
    }
    out.note = Date() >= deadline ? "ran out of time (searching below)" : "no link within \(maxParents) parents"
    return out
}

func linkBelow(_ start: AXUIElement, at point: CGPoint, deadline: Date, variant: Variant) -> URL? {
    let names = [kAXRoleAttribute, kAXURLAttribute, "AXFrame" as CFString] as CFArray
    var level = [start]
    for _ in 0..<maxDepthBelow {
        var next: [AXUIElement] = []
        for parent in level {
            for child in attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                guard Date() < deadline else { return nil }
                var result: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(child, names, [], &result) == .success,
                      let values = result as? [AnyObject], values.count == 3,
                      let frame = rect(values[2]), frame.contains(point) else { continue }
                if values[0] as? String == "AXLink" {
                    if variant == .current { return values[1] as? URL }
                    if let url = values[1] as? URL { return url }
                }
                if variant == .fixed, let url = values[1] as? URL, values[0] as? String != "AXWebArea" { return url }
                next.append(child)
            }
        }
        if next.isEmpty { return nil }
        level = next
    }
    return nil
}

// MARK: full tree

final class Node {
    let el: AXUIElement
    let parent: Node?
    let depth: Int
    var role = "?", subrole = ""
    var classes: [String] = []
    var url: URL?
    var frame: CGRect?
    var clip: CGRect = .infinite
    var kids = 0
    init(_ el: AXUIElement, _ parent: Node?) { self.el = el; self.parent = parent; depth = (parent?.depth ?? -1) + 1 }
    var tag: String {
        var s = short(role)
        if !subrole.isEmpty { s += "/" + short(subrole) }
        if !classes.isEmpty { s += "[" + classes.prefix(3).joined(separator: " ") + "]" }
        return s
    }
    func trailUp(_ n: Int) -> String {
        var parts: [String] = []; var cur: Node? = self
        while let c = cur, parts.count < n { parts.append(c.tag); cur = c.parent }
        return parts.joined(separator: " < ")
    }
    var ancestors: [Node] { var a: [Node] = []; var c = parent; while let n = c { a.append(n); c = n.parent }; return a }
}

let hintWords = ["link", "citation", "chip", "attachment", "preview", "artifact", "file-card", "source"]
func classHint(_ classes: [String]) -> String? {
    for c in classes {
        let l = c.lowercased()
        if l.hasPrefix("rounded-") || l.contains(":") || l.contains("[") { continue }
        if let w = hintWords.first(where: { l.contains($0) }) { return w }
    }
    return nil
}

let ruleSites = ["paper.design", "linear.app", "spotify.com", "discord.com"]
func urlShape(_ url: URL) -> String {
    let scheme = url.scheme?.lowercased() ?? "none"
    guard let host = url.host?.lowercased() else { return "\(scheme):(no host)" }
    let known = ruleSites.contains { host == $0 || host.hasSuffix("." + $0) }
    if !known {
        let wraps = ruleSites.contains { url.absoluteString.lowercased().contains($0) }
        let own = host.hasSuffix("claude.ai") || host.hasSuffix("anthropic.com") || host.hasSuffix("claude.com")
        return "\(scheme)://" + (own ? host : "<other host>") + (wraps ? " (wraps a rule-site address)" : "")
    }
    let parts = url.path.split(separator: "/").enumerated().map { $0.offset == 0 ? String($0.element) : "<\($0.element.count)>" }
    return "\(scheme)://\(host)/\(parts.joined(separator: "/"))" + (url.query != nil ? "?…" : "") + (url.fragment != nil ? "#…" : "")
}

func rawHit0(_ p: CGPoint) -> AXUIElement? {
    var found: AXUIElement?
    for _ in 0..<2 {
        _ = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(NSWorkspace.shared.runningApplications.first { allowedApps.contains($0.bundleIdentifier ?? "") }!.processIdentifier), Float(p.x), Float(p.y), &found)
        Thread.sleep(forTimeInterval: 0.06)
    }
    return found
}

// MARK: run

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let verbose = args.contains("--verbose")
guard AXIsProcessTrusted() else { print("No Accessibility permission for this shell."); exit(2) }
_ = NSApplication.shared
guard let claude = NSWorkspace.shared.runningApplications.first(where: { allowedApps.contains($0.bundleIdentifier ?? "") }) else {
    print("Claude is not running."); exit(2)
}
let pid = claude.processIdentifier
let appEl = AXUIElementCreateApplication(pid)
print("Claude pid \(pid), frontmost: \(NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)")

func walk() -> [Node] {
    var nodes: [Node] = [Node(appEl, nil)]
    var index = 0
    let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXURLAttribute, "AXFrame", "AXDOMClassList", kAXChildrenAttribute] as CFArray
    while index < nodes.count, index < 120_000 {
        let n = nodes[index]; index += 1
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(n.el, names, [], &result) == .success,
              let v = result as? [AnyObject], v.count == 6 else { continue }
        n.role = v[0] as? String ?? "?"
        n.subrole = v[1] as? String ?? ""
        n.url = v[2] as? URL
        n.frame = rect(v[3])
        n.classes = v[4] as? [String] ?? []
        var clip = n.parent?.clip ?? .infinite
        let clips = ["AXWindow", "AXScrollArea", "AXWebArea"].contains(n.role)
            || n.classes.contains { $0.hasPrefix("overflow-") && !$0.hasSuffix("visible") }
        if clips, let f = n.frame { clip = clip.intersection(f) }
        n.clip = clip
        if n.role == kAXMenuBarRole { continue }
        let kids = v[5] as? [AXUIElement] ?? []
        n.kids = kids.count
        for k in kids { nodes.append(Node(k, n)) }
    }
    return nodes
}
_ = walk()
Thread.sleep(forTimeInterval: 1.0)
let t0 = Date()
let nodes = walk()
print("AX elements: \(nodes.count), walk \(Int(Date().timeIntervalSince(t0) * 1000)) ms, deepest \(nodes.map(\.depth).max() ?? 0)")
let webAreas = nodes.filter { $0.role == "AXWebArea" }
print("windows: \(nodes.filter { $0.role == "AXWindow" }.count), web areas: \(webAreas.count) (nested inside another web area: \(webAreas.filter { $0.ancestors.contains { $0.role == "AXWebArea" } }.count))")
var otherPid = 0
for w in webAreas { var p: pid_t = 0; AXUIElementGetPid(w.el, &p); if p != pid { otherPid += 1 } }
print("web areas owned by another process id: \(otherPid)")
for w in webAreas {
    print("  web area depth \(w.depth), children \(w.kids), frame \(w.frame.map { "\(Int($0.width))x\(Int($0.height))" } ?? "none"), address \(w.url.map(urlShape) ?? "none")")
}

enum Kind: String { case link = "AXLink", urlOnOther = "address on non-link", classOnly = "link-like class, no address" }
struct Candidate { let node: Node; let kind: Kind }
var candidates: [Candidate] = []
for n in nodes {
    if n.role == "AXLink" { candidates.append(.init(node: n, kind: .link)) }
    else if n.url != nil, n.role != "AXWebArea", n.role != "AXWindow", n.role != "AXApplication" { candidates.append(.init(node: n, kind: .urlOnOther)) }
    else if classHint(n.classes) != nil, ["AXButton", "AXGroup", "AXImage", "AXStaticText", "AXCell", "AXPopUpButton"].contains(n.role) {
        candidates.append(.init(node: n, kind: .classOnly))
    }
}

func topOwner(at p: CGPoint) -> pid_t? {
    guard let screen = NSScreen.screens.first else { return nil }
    let number = NSWindow.windowNumber(at: NSPoint(x: p.x, y: screen.frame.maxY - p.y), belowWindowWithWindowNumber: 0)
    guard number > 0, let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[CFString: Any]] else { return nil }
    return info.first?[kCGWindowOwnerPID] as? pid_t
}

func visibleRect(_ n: Node) -> CGRect? {
    guard let f = n.frame, f.width >= 1, f.height >= 1 else { return nil }
    let v = f.intersection(n.clip)
    return v.isNull || v.width < 2 || v.height < 2 ? nil : v
}

var childrenOf: [ObjectIdentifier: [Node]] = [:]
for n in nodes { if let p = n.parent { childrenOf[ObjectIdentifier(p), default: []].append(n) } }

/// Line boxes of the text inside a link, from per-character bounds. Nil when the app gives none.
func lineRects(_ n: Node) -> [CGRect]? {
    var texts: [Node] = []
    var stack = [n]
    while let c = stack.popLast() {
        if c.role == "AXStaticText" { texts.append(c) }
        stack += childrenOf[ObjectIdentifier(c)] ?? []
    }
    var chars: [CGRect] = []
    for t in texts {
        let count = (attribute(t.el, "AXNumberOfCharacters") as? Int) ?? ((attribute(t.el, kAXValueAttribute) as? String)?.utf16.count ?? 0)
        guard count > 0 else { continue }
        let step = max(1, count / 80)
        var i = 0
        while i < count {
            var range = CFRange(location: i, length: 1)
            if let rv = AXValueCreate(.cfRange, &range) {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(t.el, "AXBoundsForRange" as CFString, rv, &out) == .success,
                   let r = rect(out as AnyObject?), r.width > 0.5, r.height > 1 { chars.append(r) }
            }
            i += step
        }
    }
    guard !chars.isEmpty else { return nil }
    var lines: [CGRect] = []
    for r in chars.sorted(by: { $0.midY < $1.midY }) {
        if let last = lines.last, abs(last.midY - r.midY) < max(3, r.height * 0.5) { lines[lines.count - 1] = last.union(r) }
        else { lines.append(r) }
    }
    return lines
}

func relation(of hit: AXUIElement?, to link: Node) -> String {
    guard let hit else { return "no element" }
    if CFEqual(hit, link.el) { return "the link itself" }
    for (i, a) in link.ancestors.enumerated() where CFEqual(hit, a.el) { return "an ancestor of the link, \(i + 1) up: \(a.tag)" }
    var cur: AXUIElement = hit
    for up in 1...40 {
        guard let p = attribute(cur, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
        cur = p as! AXUIElement
        if CFEqual(cur, link.el) { return "inside the link, \(up) below" }
        for (i, a) in link.ancestors.enumerated() where CFEqual(cur, a.el) {
            let role = attribute(hit, kAXRoleAttribute) as? String ?? "?"
            return "a \(short(role)) beside the link (meets it \(up) up, link is \(i + 1) below that point: \(a.tag))"
        }
    }
    return "unrelated element"
}

/// Why the frame-pruned search from `start` would not reach `link`.
func descentBlock(from start: AXUIElement?, to link: Node, at p: CGPoint) -> String {
    guard let start else { return "not run" }
    var chain: [Node] = [link]
    var found = false
    for a in link.ancestors { if CFEqual(a.el, start) { found = true; break }; chain.append(a) }
    guard found else { return "start is not above the link" }
    if chain.count > maxDepthBelow { return "link is \(chain.count) levels below the start (limit \(maxDepthBelow))" }
    for n in chain.reversed() {
        guard let f = n.frame else { return "no AXFrame on \(n.tag)" }
        if !f.contains(p) { return "frame of \(n.tag) does not hold the point" }
    }
    return "reachable (blocked by an earlier link, the time budget, or a stale frame)"
}

var counts: [String: Int] = [:]
func bump(_ k: String, _ by: Int = 1) { counts[k, default: 0] += by }
var failureDetail: [String: Int] = [:]
var failureExample: [String: String] = [:]
var fpDetail: [String: Int] = [:]
var slowest = 0.0, overBudget = 0, lookups = 0
var perVariant: [String: (ok: Int, bad: Int)] = ["current": (0, 0), "second call (30 ms later)": (0, 0), "fixed": (0, 0)]
var hitQuality: [String: Int] = [:]
var inventory: [String: Int] = [:]
var offscreenInventory: [String: Int] = [:]
var visibleLinks = 0, testedLinks = 0, fullyOK = 0, covered = 0, wrapped = 0, noLines = 0
var ruleLinksVisible = 0, ruleLinksOK = 0

for c in candidates {
    let n = c.node
    let vis = visibleRect(n)
    let shape = n.url.map(urlShape) ?? "no address"
    let takes = n.url.flatMap(appLink) != nil
    let key = "\(c.kind.rawValue) | \(short(n.role))\(n.subrole.isEmpty ? "" : "/" + short(n.subrole)) | \(shape)\(takes ? " [RULE TAKES]" : "") | class hint: \(classHint(n.classes) ?? "-")"
    if vis == nil { offscreenInventory[key, default: 0] += 1; if n.frame == nil { bump("link-like without AXFrame") }; continue }
    inventory[key, default: 0] += 1
    visibleLinks += 1
    if c.kind == .classOnly {
        bump("visible link-like control without an address (helper cannot know where it leads)")
        failureDetail["NO ADDRESS: \(n.trailUp(4))", default: 0] += 1
        continue
    }
    guard let url = n.url, let v = vis, let frame = n.frame else {
        bump("visible AXLink without AXURL"); failureDetail["AXLink WITHOUT AXURL: \(n.trailUp(4))", default: 0] += 1; continue
    }
    if args.contains("--no-points") { continue }

    let lines = lineRects(n)?.filter { !$0.intersection(v).isNull }
    if lines == nil { noLines += 1 }
    if (lines?.count ?? 0) > 1 { wrapped += 1 }
    func onText(_ p: CGPoint) -> Bool { guard let lines else { return true }; return lines.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }

    var points: [(String, CGPoint)] = [("center", CGPoint(x: v.midX, y: v.midY))]
    if v.width > 12 { points += [("left edge", CGPoint(x: v.minX + 4, y: v.midY)), ("right edge", CGPoint(x: v.maxX - 4, y: v.midY))] }
    if v.height > 12 { points += [("top edge", CGPoint(x: v.midX, y: v.minY + 4)), ("bottom edge", CGPoint(x: v.midX, y: v.maxY - 4))] }
    for (i, l) in (lines ?? []).enumerated() {
        let lv = l.intersection(v)
        if lv.isNull || lv.width < 3 { continue }
        points.append(("line \(i + 1) middle", CGPoint(x: lv.midX, y: lv.midY)))
        if lv.width > 16 { points += [("line \(i + 1) start", CGPoint(x: lv.minX + 3, y: lv.midY)), ("line \(i + 1) end", CGPoint(x: lv.maxX - 3, y: lv.midY))] }
    }
    for t in (childrenOf[ObjectIdentifier(n)] ?? []) where t.role != "AXStaticText" {
        if let f = t.frame?.intersection(v), !f.isNull, f.width > 2 { points.append(("child \(short(t.role)) center", CGPoint(x: f.midX, y: f.midY))) }
    }

    var allOK = true, any = false
    for (label, p) in points {
        guard topOwner(at: p) == pid else { covered += 1; continue }
        let on = onText(p)
        let r1 = linkURL(at: p, in: pid)
        lookups += 1; slowest = max(slowest, r1.ms); if r1.ms > lookupBudget * 1000 { overBudget += 1 }
        let ok1 = r1.url == url
        if on {
            any = true
            let rel = relation(of: r1.first, to: n)
            let relKey = (rel.components(separatedBy: ":").first ?? rel).replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression)
            hitQuality[relKey, default: 0] += 1
            perVariant["current"]!.ok += ok1 ? 1 : 0; perVariant["current"]!.bad += ok1 ? 0 : 1
            Thread.sleep(forTimeInterval: 0.03)
            let r2 = linkURL(at: p, in: pid)
            let ok2 = r2.url == url
            let rel2 = relation(of: r2.first, to: n)
            bump("second call answers with the link or its inside: \(rel2.hasPrefix("the link") || rel2.hasPrefix("inside"))")
            perVariant["second call (30 ms later)"]!.ok += ok2 ? 1 : 0; perVariant["second call (30 ms later)"]!.bad += ok2 ? 0 : 1
            let r3 = linkURL(at: p, in: pid, variant: .fixed)
            let ok3 = r3.url == url
            perVariant["fixed"]!.ok += ok3 ? 1 : 0; perVariant["fixed"]!.bad += ok3 ? 0 : 1
            if !ok1 {
                allOK = false
                var why: String
                if let other = r1.url {
                    why = "WRONG ADDRESS returned (\(r1.note); got \(urlShape(other)))"
                } else {
                    why = "NOTHING returned (\(r1.note)); search from hit: \(descentBlock(from: r1.first, to: n, at: p)); from top: \(descentBlock(from: r1.top, to: n, at: p))"
                }
                let k = "\(why) | hit was \(rel) | link: \(n.trailUp(5)) | second call ok: \(ok2) | fixed variant ok: \(ok3)"
                let generic = k.replacingOccurrences(of: #"\d+ (up|below|levels)"#, with: "N $1", options: .regularExpression)
                failureDetail[generic, default: 0] += 1
                failureExample[generic] = "\(label), link \(Int(frame.width))x\(Int(frame.height)), lines \(lines?.count ?? -1), \(urlShape(url))"
            }
            if ok1 && r1.viaBelow { bump("points that only resolved through the search below") }
        } else if ok1 {
            fpDetail["inside the link's box but off its text (\(label.replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression))), helper still returns the link", default: 0] += 1
        }
    }
    let outside: [(String, CGPoint)] = [
        ("6 px left", CGPoint(x: frame.minX - 6, y: (lines?.first ?? v).midY)),
        ("6 px right", CGPoint(x: frame.maxX + 6, y: (lines?.last ?? v).midY)),
        ("6 px above", CGPoint(x: v.midX, y: frame.minY - 6)),
        ("6 px below", CGPoint(x: v.midX, y: frame.maxY + 6)),
    ]
    for (label, p) in outside where topOwner(at: p) == pid && n.clip.contains(p) {
        let inSame = candidates.contains { $0.node.url == url && ($0.node.frame?.contains(p) ?? false) }
        if inSame { continue }
        let r = linkURL(at: p, in: pid)
        bump("outside points tested")
        if r.url == url { fpDetail["\(label) of the link's box, helper returns the link (\(r.note))", default: 0] += 1 }
    }
    if let lines, lines.count > 1, let firstL = lines.first, let lastL = lines.last {
        var gaps: [(String, CGPoint)] = []
        if firstL.minX > frame.minX + 12 { gaps.append(("gap before first line", CGPoint(x: frame.minX + 5, y: firstL.midY))) }
        if lastL.maxX < frame.maxX - 12 { gaps.append(("gap after last line", CGPoint(x: frame.maxX - 5, y: lastL.midY))) }
        for (label, p) in gaps where topOwner(at: p) == pid && v.contains(p) {
            let other = candidates.contains { $0.node !== n && $0.node.url != nil && ($0.node.frame?.contains(p) ?? false) }
            let r = linkURL(at: p, in: pid)
            bump("wrapped-link gap points tested")
            if r.url == url { fpDetail["\(label): helper returns the wrapped link (\(r.note))\(other ? ", another link's box also holds the point" : "")", default: 0] += 1 }
        }
    }
    if lines == nil, c.kind == .link, frame.height >= 34, frame.width > 120,
       (childrenOf[ObjectIdentifier(n)] ?? []).allSatisfy({ $0.role == "AXStaticText" }) {
        bump("links tall enough to be wrapped text (no line boxes available, corners tested)")
        for (label, p) in [("top-left corner", CGPoint(x: frame.minX + 5, y: frame.minY + 5)), ("bottom-right corner", CGPoint(x: frame.maxX - 5, y: frame.maxY - 5))]
        where topOwner(at: p) == pid && v.contains(p) {
            Thread.sleep(forTimeInterval: 0.05)
            let true2 = relation(of: rawHit0(p), to: n)   // settled answer = what the page itself says is there
            let onLink = true2.hasPrefix("the link") || true2.hasPrefix("inside")
            let r = linkURL(at: p, in: pid)
            if r.url == url && !onLink { fpDetail["wrapped link, \(label) is not on the link per the page, helper returns the link", default: 0] += 1 }
        }
    }
    if any {
        testedLinks += 1
        if allOK { fullyOK += 1 }
        if takes { ruleLinksVisible += 1; if allOK { ruleLinksOK += 1 } }
    }
}


if args.contains("--inspect") {
    func kind(_ s: String) -> String {
        if let u = URL(string: s), u.scheme != nil, u.host != nil { return "URL \(urlShape(u))" }
        if s.hasPrefix("/") || s.hasPrefix("~/") || s.range(of: #"^[\w./-]+\.[a-z]{1,5}(:\d+)?$"#, options: .regularExpression) != nil { return "file-path-like" }
        if s.range(of: #"^[\w-]+(\.[\w-]+)+(/\S*)?$"#, options: .regularExpression) != nil { return "bare-domain-like" }
        return "text"
    }
    print("\n== Link-like controls without an address ==")
    for c in candidates where c.kind == .classOnly {
        let n = c.node
        var names: CFArray?
        AXUIElementCopyAttributeNames(n.el, &names)
        var acts: CFArray?
        AXUIElementCopyActionNames(n.el, &acts)
        var strs: [String] = []
        for a in (names as? [String] ?? []) {
            if let s = attribute(n.el, a) as? String, !s.isEmpty, !["AXRole", "AXSubrole", "AXRoleDescription", "AXDOMIdentifier"].contains(a) { strs.append("\(a)=\(kind(s)),len \(s.count)") }
            if let u = attribute(n.el, a) as? URL { strs.append("\(a)=URL \(urlShape(u))") }
        }
        var kidsDesc: [String] = []
        for k in childrenOf[ObjectIdentifier(n)] ?? [] {
            let v = attribute(k.el, kAXValueAttribute) as? String ?? ""
            kidsDesc.append("\(short(k.role)):\(kind(v)),len \(v.count)")
        }
        print("  \(visibleRect(n) != nil ? "visible" : "hidden ") \(n.trailUp(3))\n      attrs: \(strs.joined(separator: "; ")) | actions: \((acts as? [String] ?? []).joined(separator: ",")) | children: \(kidsDesc.joined(separator: ", "))")
        if args.contains("--attr-names") { print("      names: \((names as? [String] ?? []).joined(separator: ","))") }
    }
    if let l = candidates.first(where: { $0.kind == .link && visibleRect($0.node) != nil && $0.node.url.flatMap(appLink) != nil })?.node {
        var names: CFArray?
        AXUIElementCopyAttributeNames(l.el, &names)
        print("\nrule link attrs: \((names as? [String] ?? []).joined(separator: ","))")
        var p: CFArray?
        AXUIElementCopyParameterizedAttributeNames(l.el, &p)
        print("rule link parameterized: \((p as? [String] ?? []).joined(separator: ","))")
        for k in childrenOf[ObjectIdentifier(l)] ?? [] {
            var p: CFArray?
            AXUIElementCopyParameterizedAttributeNames(k.el, &p)
            var nm: CFArray?
            AXUIElementCopyAttributeNames(k.el, &nm)
            print("  child \(k.tag) frame \(k.frame.map { "\(Int($0.width))x\(Int($0.height))" } ?? "none") parameterized: \((p as? [String] ?? []).joined(separator: ","))\n   attrs: \((nm as? [String] ?? []).joined(separator: ","))")
        }
        print("  link trail: \(l.trailUp(14))")
    }
    exit(0)
}

func rawHit(_ p: CGPoint) -> AXUIElement? {
    var found: AXUIElement?
    return AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(p.x), Float(p.y), &found) == .success ? found : nil
}
func generic(_ s: String) -> String { s.replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression) }

if args.contains("--cache-test") {
    // 1. How long until a repeated lookup at the same point settles, and on what.
    let links = candidates.filter { $0.kind == .link && $0.node.url != nil && visibleRect($0.node) != nil && $0.node.ancestors.contains { $0.classes.contains("group/message-row") || $0.role == "AXList" } }
        .map(\.node).filter { topOwner(at: CGPoint(x: visibleRect($0)!.midX, y: visibleRect($0)!.midY)) == pid }
    print("\n== Cache test on \(links.count) links inside messages ==")
    var settle: [String: Int] = [:]
    for delay in [0.0, 0.005, 0.02, 0.06, 0.2] {
        for l in links {
            let v = visibleRect(l)!; let p = CGPoint(x: v.midX, y: v.midY)
            // Move the app's remembered answer somewhere else first: the far corner of the window.
            if let w = nodes.first(where: { $0.role == "AXWindow" })?.frame { _ = rawHit(CGPoint(x: w.minX + 40, y: w.maxY - 40)); Thread.sleep(forTimeInterval: 0.25) }
            let a = relation(of: rawHit(p), to: l)
            Thread.sleep(forTimeInterval: delay)
            let b = relation(of: rawHit(p), to: l)
            settle["delay \(Int(delay * 1000)) ms | first: \(generic(a.components(separatedBy: ":").first!)) | again: \(generic(b.components(separatedBy: ":").first!))", default: 0] += 1
        }
    }
    for (k, v) in settle.sorted(by: { $0.key < $1.key }) { print(String(format: "%5d  %@", v, k)) }

    // 2. Does an earlier lookup on nearby plain text change the answer on the link?
    print("\n== Earlier lookup beside the link, then the link ==")
    var poison: [String: Int] = [:]
    var lookupAfter: [String: Int] = [:]
    for l in links {
        let v = visibleRect(l)!; let p = CGPoint(x: v.midX, y: v.midY)
        var beside: [(String, CGPoint)] = []
        for (i, a) in l.ancestors.prefix(5).enumerated() {
            guard let f = a.frame?.intersection(a.clip), !f.isNull else { continue }
            for q in [CGPoint(x: v.minX - 25, y: v.midY), CGPoint(x: v.maxX + 25, y: v.midY), CGPoint(x: f.minX + 30, y: f.minY + 8), CGPoint(x: f.midX, y: f.maxY - 8)] {
                guard f.contains(q), topOwner(at: q) == pid,
                      !candidates.contains(where: { $0.node.frame?.contains(q) ?? false }) else { continue }
                beside.append(("in ancestor \(i + 1) (\(short(a.role)))", q)); break
            }
        }
        for (label, q) in beside.prefix(3) {
            let primed = rawHit(q)
            Thread.sleep(forTimeInterval: 0.3)
            _ = rawHit(q)   // now the remembered answer is the true element at q
            let primedRole = primed.flatMap { attribute($0, kAXRoleAttribute) as? String } ?? "?"
            let r = linkURL(at: p, in: pid)
            let rel = relation(of: r.first, to: l)
            Thread.sleep(forTimeInterval: 0.3)
            let r2 = linkURL(at: p, in: pid)
            let rel2 = relation(of: r2.first, to: l)
            _ = primedRole
            poison["earlier point \(label) | then on link, answer: \(generic(rel.components(separatedBy: ":").first!)) | 300 ms later: \(generic(rel2.components(separatedBy: ":").first!))", default: 0] += 1
            lookupAfter["helper lookup right after: \(r.url == l.url ? "correct" : "MISS (\(r.note))")\(r.viaBelow ? " via search below" : "") | 300 ms later: \(r2.url == l.url ? "correct" : "MISS (\(r2.note))")", default: 0] += 1
        }
    }
    for (k, v) in poison.sorted(by: { $0.value > $1.value }) { print(String(format: "%5d  %@", v, k)) }
    print("")
    for (k, v) in lookupAfter.sorted(by: { $0.value > $1.value }) { print(String(format: "%5d  %@", v, k)) }
    print("slowest helper lookup in this test: \(Int(slowestAny)) ms (budget \(Int(lookupBudget * 1000)) ms)")
    exit(0)
}
func dump(_ title: String, _ d: [String: Int]) {
    print("\n== \(title) ==")
    if d.isEmpty { print("  (none)") }
    for (k, v) in d.sorted(by: { $0.value > $1.value }) { print(String(format: "%5d  %@", v, k)) }
}
dump("Visible link-like elements (kind | role | address shape | class hint)", inventory)
dump("Off-screen / clipped link-like elements (not hit-tested)", offscreenInventory)
print("\n== Hit-test results ==")
print("visible link-like: \(visibleLinks); with an address and tested: \(testedLinks); correct at every on-text point: \(fullyOK)")
print("of those the rules take: \(ruleLinksVisible), correct at every point: \(ruleLinksOK)")
print("wrapped (2+ lines): \(wrapped); links with no per-character bounds: \(noLines); points skipped, covered by another window: \(covered)")
print("lookups: \(lookups), slowest \(Int(slowest)) ms, over the \(Int(lookupBudget * 1000)) ms budget: \(overBudget)")
for (k, v) in perVariant.sorted(by: { $0.key < $1.key }) { print("  on-text points, \(k): ok \(v.ok), wrong \(v.bad)") }
dump("What the position lookup answered with (on-text points, first call)", hitQuality)
dump("Other counters", counts)
dump("FAILURES by cause", failureDetail)
if verbose { print("\n== One example per failure =="); for (k, v) in failureExample { print("  \(v)\n      <- \(k.prefix(200))") } }
dump("FALSE POSITIVES", fpDetail)
