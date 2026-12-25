// The menu bar item and its panel: on or paused, one switch per app, the day's count.

import AppKit
import CoreText
import SwiftUI

let appName = "Sidestep"

// MARK: - Settings

/// What the panel changes. Kept in the app's defaults. The only thing counted
/// is how many links were handed to an app today, never which.
@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    @Published var paused: Bool { didSet { defaults.set(paused, forKey: "paused") } }
    @Published var off: Set<String> { didSet { defaults.set(off.sorted(), forKey: "off") } }
    @Published private(set) var today = 0
    @Published var trusted = AXIsProcessTrusted()
    /// True while the click watch is running.
    var watching = false

    private init() {
        paused = defaults.bool(forKey: "paused")
        off = Set(defaults.stringArray(forKey: "off") ?? [])
        refreshCount()
    }

    /// False while paused or when that app's switch is off.
    func takes(_ appID: String) -> Bool { !paused && !off.contains(appID) }

    func toggle(_ appID: String) {
        if off.contains(appID) { off.remove(appID) } else { off.insert(appID) }
    }

    func countOne() {
        refreshCount()
        today += 1
        defaults.set(today, forKey: "count")
    }

    /// Starts from zero on a new day.
    func refreshCount() {
        let day = Settings.dayStamp()
        if defaults.string(forKey: "day") != day {
            defaults.set(day, forKey: "day")
            defaults.set(0, forKey: "count")
        }
        today = defaults.integer(forKey: "count")
    }

    private static func dayStamp() -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }
}

// MARK: - Type

/// Geist, bundled. Falls back to the system fonts when it is missing.
@MainActor
enum PanelFont {
    private static let registered: Bool = {
        for url in Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? [] {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return NSFont(name: "Geist-Regular", size: 12) != nil && NSFont(name: "GeistMono-Regular", size: 12) != nil
    }()

    static func sans(_ size: CGFloat, medium: Bool = false) -> Font {
        registered ? .custom(medium ? "Geist-Medium" : "Geist-Regular", fixedSize: size)
            : .system(size: size, weight: medium ? .medium : .regular)
    }

    static func mono(_ size: CGFloat) -> Font {
        registered ? .custom("GeistMono-Regular", fixedSize: size) : .system(size: size, design: .monospaced)
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var settings: Settings
    let installed: Set<String>
    let askForAccess: () -> Void
    var checkForUpdates: () -> Void = {}

    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    private let ink = Color.primary.opacity(0.85)
    private let quiet = Color.primary.opacity(0.4)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appName).font(PanelFont.sans(13, medium: true)).foregroundStyle(ink)
                Spacer()
                Button(action: status.action) {
                    Text(status.label).font(PanelFont.sans(13)).foregroundStyle(status.quiet ? quiet : ink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(status.hint)
            }
            .frame(height: 20)
            .padding(.bottom, 8)

            ForEach(rules, id: \.appID) { rule in
                let present = installed.contains(rule.appID)
                let on = present && !settings.off.contains(rule.appID)
                Button { settings.toggle(rule.appID) } label: {
                    HStack {
                        Text(rule.app).font(PanelFont.sans(13)).foregroundStyle(on ? ink : quiet)
                        Spacer()
                        Group {
                            if on { Circle().fill(ink) } else { Circle().strokeBorder(quiet, lineWidth: 1.5) }
                        }
                        .frame(width: 8, height: 8)
                    }
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!present)
                .accessibilityLabel(rule.app)
                .accessibilityValue(present ? (on ? "On" : "Off") : "Not installed")
                .help(present ? "" : "\(rule.app) is not installed")
            }

            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1).padding(.vertical, 10)

            if Updates.available {
                HStack {
                    Button(action: checkForUpdates) {
                        Text("Check for updates").font(PanelFont.sans(13)).foregroundStyle(ink)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(version).font(PanelFont.mono(11)).foregroundStyle(quiet)
                }
                .frame(height: 28)
            }

            HStack {
                Button { NSApp.terminate(nil) } label: {
                    Text("Quit").font(PanelFont.sans(13)).foregroundStyle(ink)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q")
                Spacer()
                Text("\(settings.today) today").font(PanelFont.mono(11)).foregroundStyle(quiet)
            }
            .frame(height: 20)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(width: 232)
        .onAppear { settings.refreshCount() }
    }

    private var status: (label: String, hint: String, quiet: Bool, action: () -> Void) {
        if !settings.trusted {
            return ("Allow access", "Open System Settings to allow Accessibility access", false, askForAccess)
        }
        if settings.paused {
            return ("Paused", "Paused. Turn on.", true, { settings.paused = false })
        }
        return ("On", "On. Pause.", false, { settings.paused = true })
    }
}

// MARK: - Menu bar item

@MainActor
final class MenuBarItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let settings = Settings.shared
    private var watching: [Any] = []

    init(askForAccess: @escaping () -> Void) {
        super.init()
        let installed = Set(rules.map(\.appID).filter {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        })
        // A menu, so the panel hangs from the menu bar like every system one.
        let panel = NSHostingView(rootView: PanelView(
            settings: settings, installed: installed,
            askForAccess: { [weak self] in
                self?.menu.cancelTracking()
                askForAccess()
            },
            checkForUpdates: { [weak self] in
                self?.menu.cancelTracking()
                Updates.check()
            }))
        panel.frame.size = panel.fittingSize
        let row = NSMenuItem()
        row.view = panel
        menu.addItem(row)
        menu.delegate = self
        item.menu = menu
        item.button?.image = MenuBarItem.glyph()
        item.button?.setAccessibilityLabel(appName)
        refresh()
        watching = [
            settings.$paused.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } },
            settings.$trusted.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } },
        ]
    }

    /// Dimmed while it is not catching clicks.
    private func refresh() {
        item.button?.appearsDisabled = settings.paused || !settings.trusted
    }

    func menuWillOpen(_ menu: NSMenu) {
        settings.refreshCount()
    }

    /// An arrow that arcs over a dot. 16 pt template image, 1.5 pt strokes.
    static func glyph() -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            NSColor.black.set()
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: 7.5, y: 5.5), radius: 5, startAngle: 180, endAngle: 0, clockwise: true)
            arc.move(to: NSPoint(x: 10.2, y: 7.3))
            arc.line(to: NSPoint(x: 12.5, y: 4.8))
            arc.line(to: NSPoint(x: 14.8, y: 7.3))
            arc.lineWidth = 1.5
            arc.lineCapStyle = .round
            arc.lineJoinStyle = .round
            arc.stroke()
            NSBezierPath(ovalIn: NSRect(x: 5.75, y: 2.75, width: 3.5, height: 3.5)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
