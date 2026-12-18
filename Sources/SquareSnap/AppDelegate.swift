import AppKit
import ApplicationServices
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let manager = WindowManager()
    private let settings = Settings.shared
    private var trustTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "square.dashed", accessibilityDescription: "SquareSnap")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        settings.onChange = { [weak self] in
            self?.manager.reconcile()
            self?.manager.refreshAll()
            self?.updateIcon()
        }
        updateIcon()

        // If launched by hand (not at login) and the icon is hidden, show the menu so the user isn't stuck.
        let launchedAtLogin = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) == false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !launchedAtLogin, self.isStatusItemHidden else { return }
                self.showMenuAtCursor()
            }
        }

        let trusted = isTrusted(prompt: true)
        debugLog("accessibility trusted = \(trusted)")
        if trusted {
            manager.start()
        } else {
            // Wait for the user to grant Accessibility access in System Settings.
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isTrusted(prompt: false) else { return }
                    self.trustTimer?.invalidate()
                    self.trustTimer = nil
                    self.manager.start()
                }
            }
        }
    }

    /// Double-clicking the app while it's running pops the menu up at the cursor,
    /// so it stays reachable even if the menu-bar icon is hidden behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMenuAtCursor()
        return false
    }

    private func showMenuAtCursor() {
        guard let menu = statusItem.menu else { return }
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    /// True when the status item is drawn where the user can't see it (behind the notch or off-screen).
    private var isStatusItemHidden: Bool {
        guard let window = statusItem.button?.window, let screen = window.screen ?? NSScreen.main else { return true }
        let frame = window.frame
        guard screen.safeAreaInsets.top > 0 else { return !screen.frame.contains(frame) }
        let left = screen.auxiliaryTopLeftArea ?? .zero
        let right = screen.auxiliaryTopRightArea ?? .zero
        return !(left.contains(frame) || right.contains(frame))
    }

    private func isTrusted(prompt: Bool) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private func updateIcon() {
        statusItem.button?.image = NSImage(
            systemSymbolName: settings.enabled ? "square.fill" : "square.dashed",
            accessibilityDescription: "SquareSnap")
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !isTrusted(prompt: false) {
            menu.addItem(item("⚠︎ Grant Accessibility Access…", #selector(openAccessibilitySettings)))
            menu.addItem(.separator())
        }

        if settings.cornerColor == .match, !manager.sampler.hasAccess {
            menu.addItem(item("⚠︎ Grant Screen Recording Access (to match colours)…", #selector(grantScreenRecording)))
            menu.addItem(.separator())
        }

        menu.addItem(item("Enabled", #selector(toggleEnabled), state: settings.enabled))
        menu.addItem(item("Pin to Menu Bar", #selector(toggleSnap), state: settings.snapToTop))
        menu.addItem(item("Square Top Corners", #selector(toggleTop), state: settings.squareTop))
        menu.addItem(item("Square Bottom Corners", #selector(toggleBottom), state: settings.squareBottom))

        let colorItem = NSMenuItem(title: "Corner Colour", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu()
        let current = settings.cornerColor
        for (title, value) in [("Match Window", Settings.CornerColor.match), ("Auto (Light/Dark)", .auto), ("Black", .black), ("White", .white)] {
            let mi = item(title, #selector(chooseColor(_:)), state: current == value)
            mi.representedObject = value.storage
            colorMenu.addItem(mi)
        }
        var isCustom = false
        if case .custom = current { isCustom = true }
        colorMenu.addItem(item(isCustom ? "Custom (\(current.storage))…" : "Custom…", #selector(chooseCustomColor), state: isCustom))
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        menu.addItem(.separator())

        let header = NSMenuItem(title: "Apps", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        // Running apps plus any selected apps that aren't running right now.
        var entries: [(id: String, name: String, icon: NSImage?)] = []
        var seen = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, seen.insert(id).inserted else { continue }
            entries.append((id, app.localizedName ?? id, app.icon))
        }
        for id in settings.bundleIDs where !seen.contains(id) {
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            let name = url.map { FileManager.default.displayName(atPath: $0.path) } ?? id
            entries.append((id, name.replacingOccurrences(of: ".app", with: ""), url.map { NSWorkspace.shared.icon(forFile: $0.path) }))
        }
        entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        for e in entries {
            let mi = item(e.name, #selector(toggleApp(_:)), state: settings.bundleIDs.contains(e.id))
            mi.representedObject = e.id
            mi.indentationLevel = 1
            if let icon = e.icon?.copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                mi.image = icon
            }
            menu.addItem(mi)
        }
        menu.addItem(item("Add App…", #selector(addApp)))
        menu.addItem(.separator())

        menu.addItem(item("Launch at Login", #selector(toggleLogin), state: SMAppService.mainApp.status == .enabled))
        menu.addItem(item("Quit SquareSnap", #selector(NSApplication.terminate(_:)), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, state: Bool? = nil, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = action == #selector(NSApplication.terminate(_:)) ? NSApp : self
        if let state { mi.state = state ? .on : .off }
        return mi
    }

    @objc private func toggleEnabled() { settings.enabled.toggle() }
    @objc private func toggleSnap() { settings.snapToTop.toggle() }
    @objc private func toggleTop() { settings.squareTop.toggle() }
    @objc private func toggleBottom() { settings.squareBottom.toggle() }

    @objc private func chooseColor(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        settings.cornerColor = Settings.CornerColor(storage: s)
    }

    @objc private func chooseCustomColor() {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.color = settings.resolvedCornerColor
        panel.setTarget(self)
        panel.setAction(#selector(colorPanelChanged(_:)))
        panel.isContinuous = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func colorPanelChanged(_ sender: NSColorPanel) {
        settings.cornerColor = .custom(sender.color.hexString)
    }

    @objc private func toggleApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        settings.toggle(id)
    }

    @objc private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var ids = settings.bundleIDs
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier { ids.insert(id) }
        }
        settings.bundleIDs = ids
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc private func grantScreenRecording() {
        manager.sampler.requestAccess()
    }

    @objc private func openAccessibilitySettings() {
        _ = isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
