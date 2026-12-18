import AppKit

/// Persisted user preferences.
@MainActor
final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    private enum Key {
        static let enabled = "enabled"
        static let snapToTop = "snapToTop"
        static let squareTop = "squareTopCorners"
        static let squareBottom = "squareBottomCorners"
        static let cornerColor = "cornerColor"
        static let bundleIDs = "bundleIDs"
    }

    enum CornerColor: Equatable {
        case match, auto, black, white, custom(String)   // match = sample each window; custom = "#RRGGBB"

        var storage: String {
            switch self {
            case .match: "match"
            case .auto: "auto"
            case .black: "black"
            case .white: "white"
            case .custom(let hex): hex
            }
        }

        init(storage: String) {
            switch storage {
            case "match": self = .match
            case "black": self = .black
            case "white": self = .white
            case let s where s.hasPrefix("#"): self = .custom(s)
            default: self = .auto
            }
        }
    }

    var onChange: (() -> Void)?

    private init() {
        defaults.register(defaults: [
            Key.enabled: true, Key.snapToTop: false, Key.squareTop: true, Key.squareBottom: true,
            Key.cornerColor: "match", Key.bundleIDs: [String](),
        ])
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled); onChange?() }
    }

    /// Pin the window's top edge to the bottom of the menu bar.
    var snapToTop: Bool {
        get { defaults.bool(forKey: Key.snapToTop) }
        set { defaults.set(newValue, forKey: Key.snapToTop); onChange?() }
    }

    /// Square off the top corners of windows that span the top of the screen.
    var squareTop: Bool {
        get { defaults.bool(forKey: Key.squareTop) }
        set { defaults.set(newValue, forKey: Key.squareTop); onChange?() }
    }

    /// Square off the bottom corners of windows that span the bottom of the screen (above the Dock).
    var squareBottom: Bool {
        get { defaults.bool(forKey: Key.squareBottom) }
        set { defaults.set(newValue, forKey: Key.squareBottom); onChange?() }
    }

    var cornerColor: CornerColor {
        get { CornerColor(storage: defaults.string(forKey: Key.cornerColor) ?? "auto") }
        set { defaults.set(newValue.storage, forKey: Key.cornerColor); onChange?() }
    }

    /// The fill colour to use right now (Auto follows light/dark mode; Match uses this until sampled).
    var resolvedCornerColor: NSColor {
        switch cornerColor {
        case .black: return .black
        case .white: return .white
        case .custom(let hex): return NSColor(hex: hex) ?? .black
        case .auto, .match:   // .match falls back to this until a window has been sampled
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return dark ? NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1)
                        : NSColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1)
        }
    }

    var bundleIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.bundleIDs) ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: Key.bundleIDs); onChange?() }
    }

    func toggle(_ bundleID: String) {
        var ids = bundleIDs
        if ids.contains(bundleID) { ids.remove(bundleID) } else { ids.insert(bundleID) }
        bundleIDs = ids
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                  green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }
}
