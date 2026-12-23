import AppKit
import ScreenCaptureKit

/// Reads the colour along a window's top and bottom edges (its title bar / bottom bar) so the corner
/// fillers can match it. Needs Screen Recording permission; samples only when asked, to keep captures rare.
@MainActor
final class ColorSampler {
    struct Edges { var top: CGColor?; var bottom: CGColor? }

    private(set) var colors: [CGWindowID: Edges] = [:]
    private var inFlight: Set<CGWindowID> = []
    private var scWindows: [CGWindowID: SCWindow] = [:]
    /// Called after new colours for a window arrive.
    var onUpdate: ((CGWindowID) -> Void)?

    var hasAccess: Bool { CGPreflightScreenCaptureAccess() }

    func requestAccess() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func forget(_ wid: CGWindowID) {
        colors[wid] = nil
        scWindows[wid] = nil
    }

    /// Capture one-point-high strips just inside the window's top and bottom edges and take their main colour.
    func sample(_ wid: CGWindowID) {
        guard hasAccess, !inFlight.contains(wid) else { return }
        inFlight.insert(wid)
        Task { @MainActor in
            defer { inFlight.remove(wid) }
            guard let window = await scWindow(wid) else { return }
            let top = await stripColor(window, fromTop: true)
            let bottom = await stripColor(window, fromTop: false)
            guard top != nil || bottom != nil else { return }
            colors[wid] = Edges(top: top, bottom: bottom)
            onUpdate?(wid)
        }
    }

    private func scWindow(_ wid: CGWindowID) async -> SCWindow? {
        if let w = scWindows[wid] { return w }
        let fetched: SCShareableContent? = await withCheckedContinuation { cont in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
                cont.resume(returning: content)
            }
        }
        guard let content = fetched else { return nil }
        for w in content.windows { scWindows[w.windowID] = w }
        return scWindows[wid]
    }

    private func stripColor(_ window: SCWindow, fromTop: Bool) async -> CGColor? {
        let size = window.frame.size
        guard size.width > 40, size.height > 20 else { return nil }
        // 4pt in from the edge: past the window's light rim, inside the title bar / bottom bar.
        let inset: CGFloat = 4
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: 0, y: fromTop ? inset : size.height - inset - 1, width: size.width, height: 1)
        config.width = Int(size.width)
        config.height = 1
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let image = await Self.capture(filter, config) else {
            // The cached SCWindow may be stale (window closed or recreated); refetch next time.
            scWindows[window.windowID] = nil
            return nil
        }
        return Self.dominantColor(in: image)
    }

    /// ScreenCaptureKit sometimes calls back with neither an image nor an error. Swift's async bridge of
    /// captureImage traps on that (try? can't catch it), so use the completion-handler form and treat it as a miss.
    private nonisolated static func capture(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async -> CGImage? {
        await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                cont.resume(returning: image)
            }
        }
    }

    /// Most common colour among samples across the strip (skipping the rounded ends), so buttons and tabs don't win.
    private static func dominantColor(in image: CGImage) -> CGColor? {
        let rep = NSBitmapImageRep(cgImage: image)
        let w = rep.pixelsWide
        guard w > 0 else { return nil }
        var counts: [UInt32: (Int, NSColor)] = [:]
        for i in 0..<24 {
            let x = Int(Double(w) * (0.1 + 0.8 * Double(i) / 23))
            guard let c = rep.colorAt(x: min(x, w - 1), y: 0)?.usingColorSpace(.sRGB), c.alphaComponent > 0.9 else { continue }
            // Bucket by 4 bits per channel so near-identical pixels count together.
            let key = (UInt32(c.redComponent * 15) << 8) | (UInt32(c.greenComponent * 15) << 4) | UInt32(c.blueComponent * 15)
            counts[key, default: (0, c)].0 += 1
        }
        return counts.values.max { $0.0 < $1.0 }?.1.cgColor
    }
}
