import SwiftUI

/// Controls where Prism lives: the Dock (with a regular window), the menu bar, or both.
/// At least one stays on so Prism can never become unreachable.
@Observable
final class AppVisibility {
    private enum Key {
        static let showsInDock = "showsInDock"
        static let showsMenuBarIcon = "showsMenuBarIcon"
    }

    private let defaults: UserDefaults

    private(set) var showsInDock: Bool
    private(set) var showsMenuBarIcon: Bool
    /// Incremented whenever Prism is reopened (Spotlight, Finder, Dock, or a second launch).
    private(set) var reopenCount = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let dock = defaults.object(forKey: Key.showsInDock) as? Bool ?? true
        var menuBar = defaults.object(forKey: Key.showsMenuBarIcon) as? Bool ?? true
        if !dock && !menuBar { menuBar = true }
        self.showsInDock = dock
        self.showsMenuBarIcon = menuBar
    }

    var canToggleDock: Bool { !showsInDock || showsMenuBarIcon }
    var canToggleMenuBarIcon: Bool { !showsMenuBarIcon || showsInDock }

    @discardableResult
    func setShowsInDock(_ show: Bool) -> Bool {
        guard show || showsMenuBarIcon else { return false }
        guard show != showsInDock else { return true }
        showsInDock = show
        defaults.set(show, forKey: Key.showsInDock)
        return true
    }

    @discardableResult
    func setShowsMenuBarIcon(_ show: Bool) -> Bool {
        guard show || showsInDock else { return false }
        guard show != showsMenuBarIcon else { return true }
        showsMenuBarIcon = show
        defaults.set(show, forKey: Key.showsMenuBarIcon)
        return true
    }

    func requestOpenMainWindow() {
        reopenCount += 1
    }
}

struct PrismApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppDelegate.model
    @State private var visibility = AppDelegate.visibility
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some Scene {
        // Defaults to both the Dock and the menu bar; in menu bar only mode this window stays
        // suppressed at launch and opens temporarily if Prism is reopened from Spotlight or Finder.
        Window("Prism", id: "main") {
            PrismPanel(model: model, visibility: visibility)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(visibility.showsInDock ? .presented : .suppressed)
        .restorationBehavior(visibility.showsInDock ? .automatic : .disabled)
        .onChange(of: visibility.reopenCount) {
            openWindow(id: "main")
            DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
        }
        .onChange(of: visibility.showsInDock) { _, showsInDock in
            applyDockVisibility(showsInDock)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            CommandGroup(replacing: .help) { ReportProblemButton() }
        }

        Window("Performance", id: "performance") {
            PerformanceView(model: model)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: menuBarInserted) {
            PrismPanel(model: model, visibility: visibility)
        } label: {
            // The app icon in line: light goes into the prism, and the three rays come out while it's splitting.
            Image(model.status == .live ? "MenuPrismLive" : "MenuPrism")
                .accessibilityLabel("Prism")
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarInserted: Binding<Bool> {
        Binding(
            get: { visibility.showsMenuBarIcon },
            set: { inserted in
                if !inserted && !visibility.showsInDock {
                    // If macOS removed the status item (e.g. Command-dragged off the menu bar),
                    // restore the Dock icon so Prism can't become unreachable.
                    visibility.setShowsInDock(true)
                }
                visibility.setShowsMenuBarIcon(inserted)
            }
        )
    }

    private func applyDockVisibility(_ showsInDock: Bool) {
        if showsInDock {
            NSApp.setActivationPolicy(.regular)
            DispatchQueue.main.async {
                guard visibility.showsInDock else { return }
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        } else {
            dismissWindow(id: "main")
            DispatchQueue.main.async {
                guard !visibility.showsInDock else { return }
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}

private extension Notification.Name {
    static let prismReopenMainWindow = Notification.Name("com.mattfalconer.Prism.reopenMainWindow")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let model = PrismModel()
    static let visibility = AppVisibility()

    private var isDuplicateInstance = false
    private var reopenObserver: NSObjectProtocol?

    private static var runningOtherInstance: NSRunningApplication? {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != getpid() })
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Two copies would both tap and play the same app, which sounds like an echo. Check before
        // promoting to .regular so a duplicate launch never flashes a second Dock icon.
        if Self.runningOtherInstance != nil {
            isDuplicateInstance = true
            return
        }
        if Self.visibility.showsInDock {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let other = Self.runningOtherInstance {
            DistributedNotificationCenter.default().postNotificationName(
                .prismReopenMainWindow,
                object: Bundle.main.bundleIdentifier,
                userInfo: nil,
                deliverImmediately: true
            )
            other.activate()
            NSApp.terminate(nil)
            return
        }
        guard !isDuplicateInstance else {
            NSApp.terminate(nil)
            return
        }

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: .prismReopenMainWindow,
            object: Bundle.main.bundleIdentifier,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Self.visibility.requestOpenMainWindow()
            }
        }

        if Self.visibility.showsInDock {
            DispatchQueue.main.async {
                guard Self.visibility.showsInDock else { return }
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        Updater.shared.start()
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "--tap-pid"), let pid = pid_t(arguments[i + 1]) { Self.model.debugTap(pid: pid) }
        if arguments.contains("--on") || UserDefaults.standard.bool(forKey: "on") { Self.model.turnOn() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // In menu bar only mode, reopening from Spotlight or Finder temporarily shows the main
        // window as an escape hatch (e.g. if the menu bar icon is obscured behind a notch).
        if !Self.visibility.showsInDock || !flag {
            Self.visibility.requestOpenMainWindow()
            return false
        }
        return true
    }

    /// Closing the window keeps the music flowing; Prism quits only when asked.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
