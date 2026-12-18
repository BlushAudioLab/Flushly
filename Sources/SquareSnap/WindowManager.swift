import AppKit
import ApplicationServices

/// Private but long-stable HIServices call (used by Rectangle, Amethyst, yabai…) mapping an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// A window that may overlap the menu bar (AppKit normally pushes windows below it).
private final class UnconstrainedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A borderless, click-through window that sits directly behind a managed window.
/// Solid bands along its top and/or bottom show only where the window's rounded corners leave gaps,
/// so those corners read as square.
@MainActor
private final class CornerFiller {
    /// Deep enough to cover the rounded corner; the rest of each band is hidden behind the window.
    static let bandDepth: CGFloat = 16

    let window: NSWindow
    let axWindow: AXUIElement
    let pid: pid_t
    /// Set while its window is being moved or resized; the filler stays hidden until it settles.
    var settle: DispatchWorkItem?
    private let top = CALayer()
    private let bottom = CALayer()

    init(axWindow: AXUIElement, pid: pid_t, color: NSColor) {
        self.axWindow = axWindow
        self.pid = pid
        window = UnconstrainedWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(top)
        view.layer?.addSublayer(bottom)
        window.contentView = view
        window.level = .normal
        window.animationBehavior = .none
        // Hidden from Mission Control/Exposé and ⌘` cycling; follows the user between Spaces.
        window.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        setColor(color)
    }

    func setColor(_ color: NSColor) { setColors(top: color.cgColor, bottom: color.cgColor) }

    func setColors(top topColor: CGColor, bottom bottomColor: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        top.backgroundColor = topColor
        bottom.backgroundColor = bottomColor
        CATransaction.commit()
    }

    /// Show the top and/or bottom band. `topExtra` is the strip above the window (under the menu bar) to cover too.
    func layout(top showTop: Bool, bottom showBottom: Bool, topExtra: CGFloat) {
        let size = window.frame.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        top.isHidden = !showTop
        bottom.isHidden = !showBottom
        let topDepth = Self.bandDepth + topExtra
        top.frame = CGRect(x: 0, y: size.height - topDepth, width: size.width, height: topDepth)
        bottom.frame = CGRect(x: 0, y: 0, width: size.width, height: Self.bandDepth)
        CATransaction.commit()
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
    let sampler = ColorSampler()

    // MARK: - Lifecycle

    func start() {
        sampler.onUpdate = { [weak self] wid in self?.applyColor(wid) }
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
        // Catch window drags on the first mouse event, before the filler can lag behind.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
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
        for wid in fillers.keys { applyColor(wid) }
        if settings.cornerColor == .match {
            for (wid, f) in fillers where f.window.isVisible { sampler.sample(wid) }
        }
        for f in fillers.values { apply(f.axWindow) }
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
        apply(window)
    }

    private func removeFiller(_ wid: CGWindowID) {
        tracked.remove(wid)
        pending.removeValue(forKey: wid)?.cancel()
        sampler.forget(wid)
        if let f = fillers.removeValue(forKey: wid) { f.settle?.cancel(); f.window.orderOut(nil) }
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
                    self?.apply(element)
                    self?.sync()
                }
            }
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            applySoon(element)
        default:
            break
        }
        sync()
    }

    private func syncSoon() {
        sync()
        // Title bars change shade when their app gains or loses focus: re-read the colours once they've redrawn.
        if settings.cornerColor == .match {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (wid, f) in self.fillers where f.window.isVisible { self.sampler.sample(wid) }
                }
            }
        }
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
            // Square off the top corners only when the window fills the whole top of its screen (touching the
            // menu bar, edge to edge), and the bottom corners only when it fills the whole bottom (above the Dock).
            let cgRect = onScreen[wid]
            let visible = cgRect.flatMap { visibleFrameInAXCoords(for: $0) }
            var squareTop = false, squareBottom = false
            if let cgRect, let visible {
                squareTop = settings.squareTop && Self.spans(.top, cgRect, of: visible)
                squareBottom = settings.squareBottom && Self.spans(.bottom, cgRect, of: visible)
            }
            guard settings.enabled, let cgRect, let visible, squareTop || squareBottom,
                  bool(filler.axWindow, "AXFullScreen") != true else {
                filler.settle?.cancel()
                filler.settle = nil
                if filler.window.isVisible { filler.window.orderOut(nil) }
                continue
            }
            // CG bounds are top-left origin; AppKit frames are bottom-left.
            var frame = NSRect(x: cgRect.minX, y: primaryHeight - cgRect.maxY, width: cgRect.width, height: cgRect.height)
            // Apps refuse to sit under the menu bar, leaving a thin strip of desktop above a window dragged to the top.
            // The filler is borderless (not constrained), so stretch it up to cover that strip.
            let topExtra = squareTop ? max(0, cgRect.minY - (visible.minY - Self.menuBarOverlap)) : 0
            frame.size.height += topExtra
            // The window moved or resized: hide the filler instead of visibly chasing it, and bring it back once still.
            if filler.window.isVisible, filler.window.frame != frame {
                filler.window.orderOut(nil)
                scheduleSettle(filler)
                continue
            }
            if filler.settle != nil { continue }
            let appearing = !filler.window.isVisible
            if filler.window.frame != frame { filler.window.setFrame(frame, display: true) }
            filler.layout(top: squareTop, bottom: squareBottom, topExtra: topExtra)
            filler.window.order(.below, relativeTo: Int(wid))
            // Window has just settled into place: read its edge colours.
            if appearing, settings.cornerColor == .match { sampler.sample(wid) }
        }
    }

    private enum Edge { case top, bottom }

    /// True when the window touches that edge of the screen's visible area (menu bar or Dock) and reaches both sides.
    private static func spans(_ edge: Edge, _ r: CGRect, of visible: CGRect) -> Bool {
        let tolerance: CGFloat = 2
        let touches = edge == .top
            ? abs(r.minY - visible.minY) <= tolerance + menuBarOverlap
            : abs(r.maxY - visible.maxY) <= tolerance
        return touches && r.minX <= visible.minX + tolerance && r.maxX >= visible.maxX - tolerance
    }

    /// Paint a filler: its window's sampled edge colours in Match mode, otherwise the chosen colour.
    private func applyColor(_ wid: CGWindowID) {
        guard let filler = fillers[wid] else { return }
        let fallback = settings.resolvedCornerColor.cgColor
        if settings.cornerColor == .match, let edges = sampler.colors[wid] {
            filler.setColors(top: edges.top ?? fallback, bottom: edges.bottom ?? fallback)
        } else {
            filler.setColors(top: fallback, bottom: fallback)
        }
    }

    /// Re-show a hidden filler once its window has stopped changing and the mouse button is up.
    private func scheduleSettle(_ filler: CornerFiller) {
        filler.settle?.cancel()
        let work = DispatchWorkItem { [weak self, weak filler] in
            MainActor.assumeIsolated {
                guard let self, let filler else { return }
                if NSEvent.pressedMouseButtons & 1 != 0 { self.scheduleSettle(filler); return }
                filler.settle = nil
                self.sync()
            }
        }
        filler.settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func windowExists(_ wid: CGWindowID) -> Bool {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]]
        return !(info?.isEmpty ?? true)
    }

    // MARK: - Pinning to the menu bar

    /// Points by which the reserved menu-bar area exceeds what's drawn (measured on a notched MacBook, Sequoia).
    static let menuBarOverlap: CGFloat = 1

    /// Pending debounced adjustments, so we don't fight a live drag.
    private var pending: [CGWindowID: DispatchWorkItem] = [:]

    /// Pin a window once the user has stopped moving or resizing it.
    private func applySoon(_ window: AXUIElement) {
        guard let wid = windowID(window) else { apply(window); return }
        pending[wid]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending[wid] = nil
                self?.apply(window)
                self?.sync()
            }
        }
        pending[wid] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Pin the window's top edge to the bottom of the menu bar.
    private func apply(_ window: AXUIElement) {
        guard settings.enabled, isManageable(window),
              let pos = axPoint(window, kAXPositionAttribute),
              let size = axSize(window, kAXSizeAttribute),
              let visible = visibleFrameInAXCoords(for: CGRect(origin: pos, size: size)) else { return }
        // Leave windows alone while they're pushed mostly off-screen (Show Desktop, Stage Manager).
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        guard visible.insetBy(dx: 0, dy: -visible.minY).contains(center) else { return }
        var targetPos = pos
        // macOS reserves slightly more than the menu bar draws, leaving a thin strip; overlap it.
        if settings.snapToTop { targetPos.y = visible.minY - Self.menuBarOverlap }

        if abs(targetPos.y - pos.y) > 0.5 { setPosition(window, targetPos) }
    }

    private func setPosition(_ window: AXUIElement, _ point: CGPoint) {
        var p = point
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v) }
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
