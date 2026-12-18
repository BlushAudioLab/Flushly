import AppKit
import ApplicationServices

/// Private but long-stable HIServices call (used by Rectangle, Amethyst, yabai…) mapping an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// A borderless, click-through, solid rectangle that sits directly behind a managed window,
/// filling in the rounded corners so the window reads as square.
@MainActor
private final class CornerFiller {
    let window: NSWindow
    let axWindow: AXUIElement
    let pid: pid_t

    init(axWindow: AXUIElement, pid: pid_t, color: NSColor) {
        self.axWindow = axWindow
        self.pid = pid
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.backgroundColor = color
        // A layer-backed view paints the colour itself, so the window is never left blank after a resize.
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        window.contentView = view
        window.level = .normal
        window.animationBehavior = .none
        // Hidden from Mission Control/Exposé and ⌘` cycling; follows the user between Spaces.
        window.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
    }

    func setColor(_ color: NSColor) {
        window.backgroundColor = color
        window.contentView?.layer?.backgroundColor = color.cgColor
    }
}

/// Watches the windows of selected apps: pins them flush to the menu bar and backs them with corner fillers.
@MainActor
final class WindowManager {
    private var observers: [pid_t: AXObserver] = [:]
    private var fillers: [CGWindowID: CornerFiller] = [:]
    private var tracked: Set<CGWindowID> = []
    private var syncTimer: Timer?
    private let settings = Settings.shared

    // MARK: - Lifecycle

    func start() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let pid { self?.stopObserving(pid) } }
        }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncSoon() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAll() }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAll() }
        }
        // Safety net for anything the notifications miss (window ordering changes, Space moves…).
        syncTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        reconcile()
    }

    /// Start/stop observers so exactly the selected, running apps are watched.
    func reconcile() {
        let wanted: Set<pid_t> = settings.enabled
            ? Set(NSWorkspace.shared.runningApplications
                .filter { $0.bundleIdentifier.map(settings.bundleIDs.contains) ?? false }
                .map(\.processIdentifier))
            : []

        for pid in observers.keys where !wanted.contains(pid) { stopObserving(pid) }
        for pid in wanted where observers[pid] == nil { startObserving(pid) }
        sync()
    }

    /// Re-apply settings (colour, pinning) to everything.
    func refreshAll() {
        let color = settings.resolvedCornerColor
        for f in fillers.values { f.setColor(color) }
        if settings.snapToTop {
            for f in fillers.values { pin(f.axWindow) }
        }
        sync()
    }

    // MARK: - Observing

    private static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXApplicationActivatedNotification, kAXApplicationHiddenNotification, kAXApplicationShownNotification,
    ]
    private static let windowNotifications = [
        kAXWindowMovedNotification, kAXWindowResizedNotification, kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
    ]

    private var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    private func startObserving(_ pid: pid_t) {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let manager = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated { manager.handle(element: element, notification: name) }
        }
        let err = AXObserverCreate(pid, callback, &observer)
        debugLog("observing pid \(pid), result \(err.rawValue)")
        guard err == .success, let observer else { return }

        let app = AXUIElementCreateApplication(pid)
        for n in Self.appNotifications { AXObserverAddNotification(observer, app, n as CFString, refcon) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer

        // Pick up windows already open. Some apps build their AX tree lazily, so retry briefly.
        for delay in [0.0, 0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.observers[pid] != nil else { return }
                    for w in self.windows(of: pid) { self.track(w, pid: pid) }
                    self.sync()
                }
            }
        }
    }

    private func stopObserving(_ pid: pid_t) {
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        for (wid, f) in fillers where f.pid == pid { removeFiller(wid) }
        tracked = tracked.filter { fillers[$0] != nil }
    }

    /// Start managing one window: per-window notifications, a filler, and pinning.
    private func track(_ window: AXUIElement, pid: pid_t) {
        guard isManageable(window), let wid = windowID(window), !tracked.contains(wid),
              let observer = observers[pid] else { return }
        tracked.insert(wid)
        debugLog("tracking window \(wid) of pid \(pid)")
        for n in Self.windowNotifications { AXObserverAddNotification(observer, window, n as CFString, refcon) }
        fillers[wid] = CornerFiller(axWindow: window, pid: pid, color: settings.resolvedCornerColor)
        pin(window)
    }

    private func removeFiller(_ wid: CGWindowID) {
        tracked.remove(wid)
        if let f = fillers.removeValue(forKey: wid) { f.window.orderOut(nil) }
    }

    private func handle(element: AXUIElement, notification: String) {
        guard settings.enabled else { return }
        switch notification {
        case kAXWindowCreatedNotification:
            let pid = pidOf(element)
            track(element, pid: pid)
            // New windows often settle their frame a moment after appearing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated {
                    self?.track(element, pid: pid)
                    self?.pin(element)
                    self?.sync()
                }
            }
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            pin(element)
        default:
            break
        }
        sync()
    }

    private func syncSoon() {
        sync()
        // Ordering changes from activation land a beat later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    // MARK: - Fillers

    /// Match every filler to its window: same frame, ordered directly behind it, hidden when the window isn't visible.
    private func sync() {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return }
        var onScreen: [CGWindowID: CGRect] = [:]
        for w in info {
            guard let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else { continue }
            onScreen[id] = rect
        }

        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        for (wid, filler) in fillers {
            // Window gone for good?
            if onScreen[wid] == nil, !windowExists(wid) {
                removeFiller(wid)
                continue
            }
            guard settings.enabled, settings.squareCorners,
                  let cgRect = onScreen[wid],
                  bool(filler.axWindow, "AXFullScreen") != true else {
                if filler.window.isVisible { filler.window.orderOut(nil) }
                continue
            }
            // CG bounds are top-left origin; AppKit frames are bottom-left.
            let frame = NSRect(x: cgRect.minX, y: primaryHeight - cgRect.maxY, width: cgRect.width, height: cgRect.height)
            if filler.window.frame != frame { filler.window.setFrame(frame, display: true) }
            filler.window.order(.below, relativeTo: Int(wid))
        }
    }

    private func windowExists(_ wid: CGWindowID) -> Bool {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]]
        return !(info?.isEmpty ?? true)
    }

    // MARK: - Pinning to the menu bar

    private func pin(_ window: AXUIElement) {
        guard settings.enabled, settings.snapToTop, isManageable(window),
              let pos = axPoint(window, kAXPositionAttribute),
              let size = axSize(window, kAXSizeAttribute),
              let visible = visibleFrameInAXCoords(for: CGRect(origin: pos, size: size)) else { return }
        // Leave windows alone while they're pushed mostly off-screen (Show Desktop, Stage Manager).
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        guard visible.insetBy(dx: 0, dy: -visible.minY).contains(center) else { return }
        guard abs(pos.y - visible.minY) > 0.5 else { return }
        var target = CGPoint(x: pos.x, y: visible.minY)
        if let v = AXValueCreate(.cgPoint, &target) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v)
        }
    }

    /// Visible frame (below the menu bar, above the Dock) of the screen holding the window, in AX coordinates
    /// (origin at the top-left of the primary display, y increasing downward).
    private func visibleFrameInAXCoords(for axRect: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        let primaryHeight = primary.frame.maxY
        func toAX(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
        }
        let center = CGPoint(x: axRect.midX, y: axRect.midY)
        let screen = NSScreen.screens.first { toAX($0.frame).contains(center) }
            ?? NSScreen.screens.max { toAX($0.frame).intersection(axRect).area < toAX($1.frame).intersection(axRect).area }
        return screen.map { toAX($0.visibleFrame) }
    }

    // MARK: - AX helpers

    /// Only standard, non-fullscreen, non-minimised windows.
    private func isManageable(_ w: AXUIElement) -> Bool {
        string(w, kAXRoleAttribute) == kAXWindowRole as String
            && string(w, kAXSubroleAttribute) == kAXStandardWindowSubrole as String
            && bool(w, kAXMinimizedAttribute) != true
            && bool(w, "AXFullScreen") != true
    }

    private func windowID(_ w: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(w, &id) == .success && id != 0 ? id : nil
    }

    private func windows(of pid: pid_t) -> [AXUIElement] {
        copy(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    private func pidOf(_ e: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        return pid
    }

    private func copy(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &value) == .success ? value : nil
    }

    private func string(_ e: AXUIElement, _ attr: String) -> String? { copy(e, attr) as? String }
    private func bool(_ e: AXUIElement, _ attr: String) -> Bool? { (copy(e, attr) as? NSNumber)?.boolValue }

    private func axPoint(_ e: AXUIElement, _ attr: String) -> CGPoint? {
        guard let v = copy(e, attr), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private func axSize(_ e: AXUIElement, _ attr: String) -> CGSize? {
        guard let v = copy(e, attr), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
