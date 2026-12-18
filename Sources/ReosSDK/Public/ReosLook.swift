import Foundation

/// The colors of a look, each `#rrggbb`. One left nil follows from `brand`,
/// `background` and `text`.
public struct ReosLookColors: Equatable {
    /// Buttons, selected answers, the recording pill.
    public var brand: String?
    /// The card and the form.
    public var background: String?
    public var text: String?
    /// The main button, when it is not the brand color, and its label.
    public var button: String?
    public var buttonText: String?
    /// The second button's fill, label and border.
    public var secondary: String?
    public var secondaryText: String?
    public var secondaryBorder: String?
    /// Links, the focus ring and selected answers.
    public var accent: String?
    /// Lines and borders.
    public var border: String?
    /// Inside a text field.
    public var field: String?
    /// The page behind a survey's or an interview's card.
    public var page: String?
    public var error: String?

    public init() {}

    var json: [String: Any] {
        var out: [String: Any] = [:]
        out["brand"] = brand
        out["background"] = background
        out["text"] = text
        out["button"] = button
        out["buttonText"] = buttonText
        out["secondary"] = secondary
        out["secondaryText"] = secondaryText
        out["secondaryBorder"] = secondaryBorder
        out["accent"] = accent
        out["border"] = border
        out["field"] = field
        out["page"] = page
        out["error"] = error
        return out
    }
}

/// How everything Reos shows in the app looks, for `Reos.setLook(_:)`.
///
/// ```swift
/// var look = ReosLook()
/// look.brand = "#2f5d43"
/// look.background = "#fff8ec"
/// look.buttons = .pill
/// look.font = "Poppins"
/// look.dark.background = "#14201a"
/// Reos.setLook(look)
/// ```
///
/// A field left nil keeps what the channel's Look settings in Reos say. A value
/// Reos cannot use is left out, and a pair of colors nobody could read is moved
/// to the nearest one they can.
@dynamicMemberLookup
public struct ReosLook: Equatable {
    /// The shape of the buttons. `buttonRadius` goes before it.
    public enum Buttons: String { case square, rounded, pill }
    /// `.auto` follows the phone.
    public enum Theme: String { case auto, light, dark }
    public enum TextSize: String { case small, normal, large }
    public enum Shadow: String {
        /// No shadow. Not `none`, which Swift would read as nil: not set.
        case off = "none"
        case soft, strong
    }
    public enum Spacing: String { case compact, normal, roomy }
    /// `.cover` spans the top of the card.
    public enum LogoSize: String { case small, large, cover }
    public enum Align: String { case start, center }
    public enum ButtonLayout: String { case stacked, side }
    public enum SecondaryStyle: String { case link, button }

    /// `look.brand` is `look.colors.brand`, and so for each of them.
    public var colors = ReosLookColors()
    /// What differs when it is drawn dark; the rest follows from `colors`.
    public var dark = ReosLookColors()

    /// A font family: one Reos offers, `"system"`, or one of the app's own. The
    /// SDK finds the files of a font the app registered (`UIAppFonts`) by its
    /// name; give them in `fontFiles` otherwise.
    public var font: String?
    /// Titles and questions, when not in `font`.
    public var titleFont: String?
    /// The files `font` is in, when the SDK cannot find them: at most four, 1 MB together.
    public var fontFiles: [ReosFontFile] = []
    /// The files `titleFont` is in.
    public var titleFontFiles: [ReosFontFile] = []
    /// 400 to 800.
    public var titleWeight: Int?
    public var textSize: TextSize?
    public var theme: Theme?
    public var buttons: Buttons?
    /// Corners of cards and sheets in points, 0 to 24; buttons and fields follow it.
    public var radius: Int?
    public var buttonRadius: Int?
    public var fieldRadius: Int?
    /// Around a card and its fields in points, 0 to 4.
    public var borderWidth: Int?
    public var shadow: Shadow?
    public var spacing: Spacing?
    public var align: Align?
    public var buttonLayout: ButtonLayout?
    public var secondaryStyle: SecondaryStyle?
    /// The prompt card's picture: the address of one uploaded to Reos, or a
    /// `data:` one up to 200 KB.
    public var logo: String?
    public var logoSize: LogoSize?
    /// Lines in your own words, by language and then by line:
    /// `["en": ["send": "Off it goes"]]`.
    public var texts: [String: [String: String]] = [:]

    /// A look that came as JSON (`init(json:)`), under what is set here.
    private var given = Data()

    public init() {}

    public subscript(dynamicMember field: WritableKeyPath<ReosLookColors, String?>) -> String? {
        get { colors[keyPath: field] }
        set { colors[keyPath: field] = newValue }
    }

    /// For the React Native and Flutter wrappers: a look as the JSON the web
    /// SDK's `Reos.setLook` takes. nil when it is not an object.
    @_spi(ReosWrapper)
    public init?(json text: String) {
        let data = Data(text.utf8)
        guard let object = Self.object(data) else { return nil }
        given = data
        font = object["font"] as? String
        titleFont = object["titleFont"] as? String
    }

    private static func object(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        let value = try? JSONSerialization.jsonObject(with: data)
        return value as? [String: Any]
    }

    /// As the page takes it (`hello` `look`).
    var json: [String: Any] {
        var out: [String: Any] = Self.object(given) ?? [:]
        for (key, value) in colors.json { out[key] = value }
        let darkColors = dark.json
        if !darkColors.isEmpty { out["dark"] = darkColors }
        if !texts.isEmpty { out["texts"] = texts }
        func put(_ key: String, _ value: Any?) {
            if let value { out[key] = value }
        }
        put("font", font)
        put("titleFont", titleFont)
        put("titleWeight", titleWeight)
        put("textSize", textSize?.rawValue)
        put("theme", theme?.rawValue)
        put("buttons", buttons?.rawValue)
        put("radius", radius)
        put("buttonRadius", buttonRadius)
        put("fieldRadius", fieldRadius)
        put("borderWidth", borderWidth)
        put("shadow", shadow?.rawValue)
        put("spacing", spacing?.rawValue)
        put("align", align?.rawValue)
        put("buttonLayout", buttonLayout?.rawValue)
        put("secondaryStyle", secondaryStyle?.rawValue)
        put("logo", logo)
        put("logoSize", logoSize?.rawValue)
        return out
    }
}

/// One file of a font the app carries, for `ReosLook.fontFiles`: `.ttf`,
/// `.otf`, `.woff` or `.woff2`.
public struct ReosFontFile: Equatable {
    enum Source: Equatable {
        case url(URL)
        case data(Data)
    }

    let source: Source
    let weight: Int

    /// A file in the app, such as `Bundle.main.url(forResource: "Poppins-Regular", withExtension: "ttf")`.
    public init(url: URL, weight: Int = 400) {
        source = .url(url)
        self.weight = weight
    }

    public init(data: Data, weight: Int = 400) {
        source = .data(data)
        self.weight = weight
    }
}
