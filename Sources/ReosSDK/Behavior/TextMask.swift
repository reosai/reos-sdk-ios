import Foundation

/// Text that leaves the device in an event: labels and error messages.
enum TextMask {
    private static let email = try? NSRegularExpression(pattern: "[^\\s@]+@[^\\s@]+", options: [])

    /// Whitespace runs read as one space, control characters dropped,
    /// trimmed; e-mail addresses as `•••@•••` and digits as `•` unless the
    /// preset is `basic`; cut to `units` UTF-16 units. nil when empty, and
    /// always nil under `strict` (no text is sent).
    static func label(_ raw: String?, preset: MaskingPreset, units: Int) -> String? {
        guard preset != .strict, let raw else { return nil }
        var text = ScreenKey.collapseWhitespace(raw, with: " ")
        text = String(String.UnicodeScalarView(text.unicodeScalars.filter { !ScreenKey.isControl($0) }))
        text = ScreenKey.trimJS(text)
        if preset == .moderate { text = maskDigitsAndEmails(text) }
        text = ScreenKey.trimJS(ScreenKey.prefixUTF16(text, units))
        return text.isEmpty ? nil : text
    }

    static func maskDigitsAndEmails(_ text: String) -> String {
        var out = text
        if let email {
            out = email.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "•••@•••")
        }
        return String(String.UnicodeScalarView(out.unicodeScalars.map { scalar in
            scalar.properties.numericType == .decimal ? "•" : scalar
        }))
    }
}
