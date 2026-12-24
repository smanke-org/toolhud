import AppKit
import SwiftUI
import ToolHUDKit

// `toolhud <command>` (the app binary under a short name): run it against the running app and
// exit, without starting a second copy. See Agent/AgentCLI.swift.
if let code = AgentCLI.runIfRequested() { exit(code) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// A test copy of the agent CLI stays out of the Dock.
app.setActivationPolicy(AppPresence.showInDock && !AgentSocket.isTestRun ? .regular : .accessory)
app.run()

/// Quits ToolHUD without asking: for quitting itself (installing an update, ending a test).
@MainActor
enum QuitConfirmation {
    private(set) static var confirmed = false

    static func quitNow() {
        confirmed = true
        NSApp.terminate(nil)
    }
}

/// Launch, the menu bar item, the Dock menu, and reopening.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?

    /// Actions per day for the HabitLens widget on iPhone; inert until the build carries the
    /// HabitLens CloudKit container.
    private func startHabitLens() {
        HabitPublisher.defaults = Preferences.defaults
        HabitPublisher.shared.start(app: "toolHUD") { ActivityStore.shared.launchesPerDay() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppPresence.followWindows()
        AppAppearance.start()
        let mainMenu = AppPresence.mainMenu(appName: AppInfo.name, settingsTitle: "Settings…",
                                            target: self, settings: #selector(showSettings))
        // Right below About in the app menu.
        mainMenu.items.first?.submenu?.insertItem(item("Our other apps…", #selector(showOtherApps)), at: 1)
        // Help menu, with the standard ⌘? (macOS adds its search field).
        let helpItem = NSMenuItem()
        let help = NSMenu(title: "Help")
        help.addItem(item("\(AppInfo.name) Help", #selector(showHelp), key: "?"))
        helpItem.submenu = help
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = help
        NSApp.mainMenu = mainMenu

        // Set at the end of the first launch, so its absence means a brand-new install.
        let newInstall = !UserDefaults.standard.bool(forKey: "askedForAccessibility")
        #if DEBUG
        // A test run of the agent CLI (APP_STORE): its own settings and activity file, and the
        // agent socket. Nothing else starts: no sync, shortcut, mouse triggers, key tap, menu
        // bar item, menu hub, ShortcutsLens report (unless asked for below), updater or
        // Accessibility prompt.
        if AgentSocket.isTestRun {
            _ = Preferences.shared
            AgentSocket.listen { AgentRouter.handle($0) }
            // HabitLens publishing in a test copy, only when asked (HABITLENS_DEBUG_PUBLISH=1).
            if ProcessInfo.processInfo.environment["HABITLENS_DEBUG_PUBLISH"] == "1" { startHabitLens() }
            // TOOLHUD_TEST_SHORTCUTS: also the HUD shortcut (it opens nothing here) and the
            // ShortcutsLens report, on the test suite's settings, to test Change Shortcut.
            if ProcessInfo.processInfo.environment["TOOLHUD_TEST_SHORTCUTS"] != nil {
                HotKeyCenter.shared.apply()
                HotKeyCenter.shared.startShortcutsLensReport()
            }
            return
        }
        // Screenshot runs share the installed app's settings, so they stage and stop there.
        if DebugHooks.run() { return }
        #endif
        // `toolhud` and the MCP server talk to the app through this.
        AgentSocket.listen { AgentRouter.handle($0) }
        if newInstall { SettingsSync.shared.adoptOnNewInstall() }
        SettingsSync.shared.start()
        ActivitySync.shared.start()
        startHabitLens()

        HUDController.shared.start()
        HotKeyCenter.shared.apply()
        HotKeyCenter.shared.startShortcutsLensReport()
        AccessibilityTrust.shared.onChange = {
            MouseTriggers.shared.apply()
            ExtraTriggers.shared.apply()
        }
        AccessibilityTrust.shared.start()
        MouseTriggers.shared.apply()
        ExtraTriggers.shared.apply()

        setUpStatusItem()
        MenuHubHost.shared.apply()
        NotificationCenter.default.addObserver(forName: AppPresence.menuBarDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { [weak self] in
                self?.statusItem?.isVisible = AppPresence.showInMenuBar
                // With no icon of its own, ToolHUD gives the other apps theirs back.
                MenuHubHost.shared.apply()
            }
        }
        // An app installed or updated while ToolHUD runs shows up the next time it's needed.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LensDirectory.shared.refresh() }
        }

        // The mouse triggers and keystroke buttons need Accessibility; ask once on first
        // launch so they work the first time they're used.
        if newInstall {
            UserDefaults.standard.set(true, forKey: "askedForAccessibility")
            if !AccessibilityTrust.shared.isTrusted { AccessibilityTrust.shared.request() }
        }

        AutoUpdater.shared.start(newInstall: newInstall)
        if newInstall || (!AppPresence.showInMenuBar && !AppPresence.showInDock) { showSettings() }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = AppPresence.dockMenu(title: "Settings…", target: self, action: #selector(showSettings))
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item("Show HUD", #selector(showHUD)), at: 0)
        return menu
    }

    /// Opening the app again (from Applications, Spotlight, or the Dock tile) shows Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if AgentSocket.isTestRun { return }
        MenuHubHost.shared.stop()
        ActivitySync.shared.flush()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting asks first, while "Ask before quitting" is on in Settings › General. Not when
    /// the Mac is logging out, restarting or shutting down (macOS gives the quit a reason
    /// then), and not when ToolHUD quits itself to install an update.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let systemQuit = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        guard Preferences.shared.confirmQuit, !QuitConfirmation.confirmed, !systemQuit else { return .terminateNow }

        // A menu bar app needs to be a regular one for the alert to come to the front; the
        // old policy goes back a runloop turn later, once the alert is gone (AppKit ignores
        // it while the modal still holds the app active).
        let previousPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        defer { DispatchQueue.main.async { NSApp.setActivationPolicy(previousPolicy) } }

        let alert = NSAlert()
        alert.messageText = "Quit \(AppInfo.name)?"
        alert.informativeText = "The HUD's shortcut and mouse trigger stop working, and apps in ToolHUD's menu go back to their own icons."
        // NSAlert puts a Cancel button on Esc, and Quit has no key, so Return does nothing:
        // quitting takes a click on Quit, never a stray keystroke.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit").keyEquivalent = ""
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        alert.layout()
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)

        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        if alert.suppressionButton?.state == .on { Preferences.shared.confirmQuit = false }
        return .terminateNow
    }

    /// `toolhud://show` opens the HUD (`?ring=Safari` an app's ring or a folder, by name),
    /// `toolhud://repeat` runs the last action again, and `toolhud://settings` opens
    /// Settings, for Shortcuts, scripts and our other apps.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "toolhud" {
            switch url.host {
            case "show":
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ring" }?.value
                guard let name else {
                    showHUD()
                    continue
                }
                let prefs = Preferences.shared
                guard let ring = RingLookup.find(name, appRings: prefs.appRingsEnabled ? prefs.appRings : [],
                                                 buttons: prefs.foldersEnabled ? prefs.allButtons : []) else {
                    Toast.show("ToolHUD has no ring or folder called “\(name)”.", symbol: "questionmark.circle")
                    continue
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HUDController.shared.show(atScreenCenter: true, ring: ring) }
                }
            case "repeat":
                HUDController.shared.repeatLast()
            default:
                showSettings()
            }
        }
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "circle.circle", accessibilityDescription: AppInfo.name)
        image?.isTemplate = true
        item.button?.image = image
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        item.isVisible = AppPresence.showInMenuBar
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let show = item("Show HUD", #selector(showHUD))
        if let shortcut = Preferences.shared.hotKey?.menuKeyEquivalent {
            show.keyEquivalent = shortcut.key
            show.keyEquivalentModifierMask = shortcut.mask
        }
        menu.addItem(show.showIcon("circle.circle"))

        if !AccessibilityTrust.shared.isTrusted {
            menu.addItem(.separator())
            let warn = NSMenuItem(title: "Allow Mouse Triggers and Keystrokes…", action: #selector(allowAccessibility), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn.showIcon("exclamationmark.triangle"))
        }
        MenuHubHost.shared.addItems(to: menu)

        menu.addItem(.separator())
        let helpEntry = item("\(AppInfo.name) Help", #selector(showHelp))
        helpEntry.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)
        menu.addItem(helpEntry)
        menu.addItem(item("Settings…", #selector(showSettings), key: ",").showIcon("gearshape"))
        if let staged = AutoUpdater.shared.staged {
            menu.addItem(item("Update to \(staged.version) Now (Otherwise Installs When Idle)", #selector(installUpdateNow)).showIcon("arrow.down.circle"))
        } else if let pending = UpdateAvailability.shared.pending {
            menu.addItem(item("Update to \(pending)…", #selector(checkForUpdates)).showIcon("arrow.down.circle"))
        } else {
            menu.addItem(item("Check for Updates…", #selector(checkForUpdates)).showIcon("arrow.down.circle"))
        }
        menu.addItem(item("About \(AppInfo.name)", #selector(showAbout)))
        menu.addItem(item("Our other apps…", #selector(showOtherApps)))
        // The version is in About and Settings › Sync & Updates.
        menu.addItem(.separator())
        menu.addItem(item("Quit \(AppInfo.name)", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    /// From a menu the pointer is up at the menu bar, so the HUD opens mid-screen instead.
    @objc func showHUD() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { HUDController.shared.show(atScreenCenter: true) }
        }
    }
    @objc func showSettings() { SettingsWindow.shared.show() }
    @objc func showHelp() { HelpWindow.shared.show() }
    @objc func checkForUpdates() { UpdateController.checkForUpdates() }
    @objc func installUpdateNow() { AutoUpdater.shared.installNow() }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func allowAccessibility() {
        AccessibilityTrust.shared.request()
        AccessibilityTrust.shared.openSettings()
    }

    /// The developer's site, which lists every app.
    @objc func showOtherApps() {
        if let url = URL(string: "https://stevemanke.com/") { NSWorkspace.shared.open(url) }
    }
    @objc func showAbout() {
        AppPresence.willShowWindow()
        NSApp.activate(ignoringOtherApps: true)
        AppInfo.showAbout()
    }
}
