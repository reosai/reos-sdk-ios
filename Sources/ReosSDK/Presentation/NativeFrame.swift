import UIKit

/// How the SDK draws what is not the page: the card, the sheet, the spinner,
/// the pills and the screen for a page that does not load
/// (`setFrame`). Reos works the colors out, for `init` and for every page, so
/// nothing here derives one. What nobody chose stays the SDK's own.
struct NativeFrame: Equatable {
    enum Shadow: String { case none, soft, strong }

    /// As round as it is high.
    static let pillRadius: CGFloat = 100

    var surface: UIColor
    var page: UIColor
    var text: UIColor
    var button: UIColor
    var buttonText: UIColor
    var recording: UIColor
    /// nil: the system's gray.
    var accent: UIColor?
    /// nil: 16 for the card, the system's own for a sheet.
    var radius: CGFloat?
    var buttonRadius: CGFloat = NativeFrame.pillRadius
    var borderWidth: CGFloat = 0
    var borderColor: UIColor = .clear
    var shadow: Shadow = .soft
    var margin: CGFloat = 8
    /// Its colors follow the phone's light and dark by themselves.
    var isOwn = false

    /// Before Reos said anything.
    static let own = NativeFrame(
        surface: .systemBackground,
        page: .systemBackground,
        text: .label,
        button: .label,
        buttonText: .systemBackground,
        recording: .systemRed,
        isOwn: true
    )

    /// nil when a color is missing or is none: the frame stays as it was.
    static func parse(_ raw: Any?) -> NativeFrame? {
        guard let json = raw as? [String: Any] else { return nil }
        func color(_ key: String) -> UIColor? {
            json.string(key).flatMap { UIColor(reosHex: $0) }
        }
        guard let surface = color("surface"), let page = color("page"), let text = color("text") else { return nil }
        guard let button = color("button"), let buttonText = color("buttonText") else { return nil }
        guard let recording = color("recording"), let accent = color("accent") else { return nil }
        var frame = NativeFrame(
            surface: surface, page: page, text: text, button: button, buttonText: buttonText, recording: recording
        )
        frame.accent = accent
        func size(_ value: Double?, upTo most: CGFloat) -> CGFloat? {
            guard let value else { return nil }
            return min(most, max(0, CGFloat(value)))
        }
        frame.radius = size(json.number("radius"), upTo: 40)
        frame.buttonRadius = size(json.number("buttonRadius"), upTo: pillRadius) ?? pillRadius
        if let border = json.object("border") {
            let edge = border.string("color").flatMap { UIColor(reosHex: $0) }
            if let edge {
                frame.borderColor = edge
                frame.borderWidth = size(border.number("width"), upTo: 4) ?? 0
            }
        }
        frame.shadow = json.string("shadow").flatMap { Shadow(rawValue: $0) } ?? .soft
        switch json.string("spacing") {
        case "compact": frame.margin = 4
        case "roomy": frame.margin = 16
        default: frame.margin = 8
        }
        return frame
    }

    /// What the web content stands on, up to the edges of the screen or the sheet.
    func background(_ style: PresentationStyle) -> UIColor {
        style == .fullscreen ? page : surface
    }

    /// For what the system draws on it (a sheet's grabber, the status bar).
    func interfaceStyle(_ style: PresentationStyle) -> UIUserInterfaceStyle {
        if isOwn { return .unspecified }
        return background(style).reosIsLight ? .light : .dark
    }
}

/// What native draws in: the frame the open page sent for the phone's light
/// or dark mode, else the channel's (`init`) with the app's look over it. A
/// look set in code drops what pages drew; a new channel look waits until the
/// open page closes, since that page still draws from the old one.
struct FrameCache {
    private(set) var channel: NativeFrames?
    private var drawn: [Bool: NativeFrame] = [:]
    private var stale = false

    /// False when `frames` is the channel look already known.
    @discardableResult
    mutating func channelChanged(_ frames: NativeFrames?, pageOpen: Bool) -> Bool {
        if frames == channel { return false }
        channel = frames
        if pageOpen {
            stale = true
        } else {
            drawn = [:]
        }
        return true
    }

    /// The open page keeps drawing from the channel it loaded with: a stale
    /// mark stays.
    mutating func lookSet() {
        drawn = [:]
    }

    mutating func drew(_ frame: NativeFrame, night: Bool) {
        drawn[night] = frame
    }

    mutating func pageClosed() {
        guard stale else { return }
        stale = false
        drawn = [:]
    }

    func frame(look: AppLook?, night: Bool) -> NativeFrame {
        if let frame = drawn[night] { return frame }
        return NativeFrames.before(channel, look: look, night: night)
    }
}

/// The frames of the channel's look (`init` `frame`), and which of them it
/// wants: light, dark or auto.
struct NativeFrames: Equatable {
    let light: NativeFrame
    let dark: NativeFrame
    let theme: String

    static func parse(_ raw: Any?) -> NativeFrames? {
        guard let json = raw as? [String: Any] else { return nil }
        guard let light = NativeFrame.parse(json["light"]), let dark = NativeFrame.parse(json["dark"]) else { return nil }
        return NativeFrames(light: light, dark: dark, theme: json.string("theme") ?? "auto")
    }

    /// The frame before a page said how it looks: the channel's, over it what
    /// the app set.
    static func before(_ frames: NativeFrames?, look: AppLook?, night: Bool) -> NativeFrame {
        let isDark: Bool
        switch look?.theme ?? frames?.theme {
        case "light": isDark = false
        case "dark": isDark = true
        default: isDark = night
        }
        let channel = isDark ? frames?.dark : frames?.light
        return look?.over(channel, dark: isDark) ?? channel ?? .own
    }
}

/// What the app set with `Reos.setLook`: the page puts it over the channel's
/// look. Main thread, except `readFonts`.
final class AppLook {
    let json: [String: Any]
    private let look: ReosLook
    /// The app's own fonts, once they are read.
    var siteFont: [String: Any]?
    var siteTitleFont: [String: Any]?

    init(_ look: ReosLook) {
        self.look = look
        json = look.json
    }

    /// Any thread; the title's is nil when titles are in the same font.
    func readFonts() -> (body: [String: Any]?, title: [String: Any]?) {
        let body = look.font.flatMap { LookFonts.read($0, files: look.fontFiles, titleWeight: look.titleWeight) }
        guard let title = look.titleFont, title != look.font else { return (body, nil) }
        return (body, LookFonts.read(title, files: look.titleFontFiles, titleWeight: look.titleWeight))
    }

    /// What `hello` and `lookChanged` carry.
    var message: [String: Any] {
        var out: [String: Any] = ["look": json]
        if let siteFont { out["siteFont"] = siteFont }
        if let siteTitleFont { out["titleFont"] = siteTitleFont }
        return out
    }

    /// light, dark or auto, when the app said.
    var theme: String? { json.string("theme") }

    /// `frame` on the app's own background and with its corners: only until the
    /// first page says how it really looks, since nothing here works colors
    /// out. nil without a background.
    func over(_ frame: NativeFrame?, dark: Bool) -> NativeFrame? {
        let colors = dark ? json.object("dark") : json
        func color(_ key: String) -> UIColor? {
            colors?.string(key).flatMap { UIColor(reosHex: $0) }
        }
        guard let surface = color("background") else { return nil }
        var next = frame ?? .own
        next.surface = surface
        next.page = color("page") ?? surface
        next.text = surface.reosIsLight ? .black : .white
        next.accent = nil
        if let radius = json.number("radius") { next.radius = min(40, max(0, CGFloat(radius))) }
        next.isOwn = false
        return next
    }
}

extension UIColor {
    /// Whether dark marks read better on it than light ones.
    var reosIsLight: Bool {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        guard getRed(&red, green: &green, blue: &blue, alpha: nil) else { return true }
        let r = 0.2126 * pow(Double(red), 2.2)
        let g = 0.7152 * pow(Double(green), 2.2)
        let b = 0.0722 * pow(Double(blue), 2.2)
        return r + g + b > 0.225
    }
}
