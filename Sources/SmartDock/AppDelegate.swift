import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = FillController()
    private let updater = UpdateChecker()
    private var statusItem: NSStatusItem!
    private var signalSources: [DispatchSourceSignal] = []
    private var permissionPoll: Timer?
    private var settingsWindow: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would fight over the Dock (e.g. a stale login item plus a manual
        // launch), so a second copy hands over to the first and quits.
        let me = NSRunningApplication.current
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0.processIdentifier != me.processIdentifier }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        controller.onStatusChange = { [weak self] _ in self?.updateIcon() }
        updateIcon()

        installSignalHandlers()
        updater.start()

        // `open SmartDock.app --args --settings` opens straight into Settings.
        if CommandLine.arguments.contains("--settings") { openSettings() }

        if !AX.isTrusted {
            AX.requestTrust()
            // Pick up the grant as soon as it happens, without a relaunch.
            permissionPoll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard AX.isTrusted else { return }
                timer.invalidate()
                self?.controller.start()
                self?.updateIcon()
            }
        } else {
            controller.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    /// Restore the Dock if we're killed (logout, `kill`, Ctrl-C).
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.controller.shutdown()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: Menu bar

    /// Full-strength icon while SmartDock is working on this display, dimmed (like a
    /// switched-off Wi-Fi icon) while it's paused or the current display is too large.
    private func updateIcon() {
        let symbol: String
        var dimmed = false
        switch controller.status {
        case .hiding:
            symbol = "dock.arrow.down.rectangle"
        case .watching, .excluded:
            symbol = "dock.rectangle"
        case .ineligibleDisplay, .userAutoHide:
            symbol = "dock.rectangle"
            dimmed = true
        case .disabled:
            symbol = "rectangle.dashed"
            dimmed = true
        case .needsPermission:
            symbol = "exclamationmark.triangle"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "SmartDock")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = dimmed
        statusItem.button?.toolTip = String(format: NSLocalizedString("SmartDock: %@", comment: ""), statusText)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if let update = updater.available {
            let title = String(format: NSLocalizedString("Download SmartDock %@…", comment: ""), update.version)
            menu.addItem(item(title, #selector(downloadUpdate)))
            menu.addItem(.separator())
        }

        if controller.status == .needsPermission {
            menu.addItem(item(NSLocalizedString("Grant Accessibility Access…", comment: ""), #selector(openAccessibilitySettings)))
            menu.addItem(.separator())
        }

        let enabled = item(NSLocalizedString("Hide Dock for Filled Windows", comment: ""), #selector(toggleEnabled))
        enabled.state = controller.isEnabled ? .on : .off
        menu.addItem(enabled)

        let tiles = item(NSLocalizedString("Include Halves & Quarters", comment: ""), #selector(toggleTiles))
        tiles.state = controller.includesTiles ? .on : .off
        tiles.isEnabled = controller.isEnabled
        tiles.indentationLevel = 1
        menu.addItem(tiles)

        menu.addItem(.separator())
        menu.addItem(item(NSLocalizedString("Check for Updates…", comment: ""), #selector(checkForUpdates)))
        menu.addItem(item(NSLocalizedString("Settings…", comment: ""), #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item(NSLocalizedString("Quit SmartDock", comment: ""), #selector(quit), key: "q"))
    }

    private var statusText: String {
        switch controller.status {
        case .needsPermission: return NSLocalizedString("Needs Accessibility access", comment: "")
        case .disabled: return NSLocalizedString("Paused", comment: "")
        case .userAutoHide: return NSLocalizedString("Dock auto-hide is already on", comment: "")
        case .ineligibleDisplay(let size):
            return String(format: NSLocalizedString("Inactive on this display (%@)", comment: ""), size)
        case .watching: return NSLocalizedString("Watching for filled windows", comment: "")
        case .hiding(let app):
            return String(format: NSLocalizedString("Dock hidden for %@", comment: ""), app)
        case .excluded(let app):
            return String(format: NSLocalizedString("Dock kept for %@", comment: ""), app)
        }
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleEnabled() {
        controller.isEnabled.toggle()
        updateIcon()
        settingsWindow?.model.refresh()
    }

    @objc private func toggleTiles() {
        controller.includesTiles.toggle()
        settingsWindow?.model.refresh()
    }

    @objc private func openSettings() {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(controller: controller, updater: updater) }
        settingsWindow?.present()
    }

    @objc private func downloadUpdate() {
        guard let update = updater.available else { return }
        NSWorkspace.shared.open(update.downloadURL)
    }

    @objc private func checkForUpdates() {
        updater.check { [weak self] result in
            let alert = NSAlert()
            switch result {
            case .success(let update?):
                alert.messageText = String(format: NSLocalizedString("SmartDock %@ is available", comment: ""), update.version)
                alert.informativeText = String(format: NSLocalizedString("You have %@. Download the new version and drag it into Applications to replace this one.", comment: ""), UpdateChecker.currentVersion)
                alert.addButton(withTitle: NSLocalizedString("Download", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
            case .success(nil):
                alert.messageText = NSLocalizedString("You're up to date", comment: "")
                alert.informativeText = String(format: NSLocalizedString("SmartDock %@ is the latest version.", comment: ""), UpdateChecker.currentVersion)
            case .failure(let error):
                alert.messageText = NSLocalizedString("Couldn't check for updates", comment: "")
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
            }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn, case .success(.some) = result {
                self?.downloadUpdate()
            }
        }
    }

    @objc private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
