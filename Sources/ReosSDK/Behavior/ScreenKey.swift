import Foundation

/// Screen keys, exactly as
/// the server's `screenName` / `screenKey` make them: the tests run the
/// server's own vectors.
///
/// Lengths are counted in UTF-16 code units, as JavaScript counts them, and
/// "whitespace" is JavaScript's `\s`, so a name keys the same on the device
/// and on the server.
enum ScreenKey {
    static let host = "app"
    static let prefix = "app/"
    /// `SCREEN_NAME_MAX_CHARS`.
    static let maxNameUnits = 200
    /// `PAGE_KEY_MAX_CHARS`.
    static let maxKeyUnits = 512
    /// `ID_LIKE_CHARS`: a segment this long is an id.
    static let idLikeUnits = 24

    /// The screen name as rules match it: trimmed, whitespace runs as `_`,
    /// control characters, `?` and `#` dropped, id-like segments as `*`, at
    /// most 200 UTF-16 units, no trailing `/`. Empty when nothing is left.
    static func name(_ raw: String) -> String {
        let underscored = collapseWhitespace(trimJS(raw), with: "_")
        var cleaned = String.UnicodeScalarView()
        for scalar in underscored.unicodeScalars where !isControl(scalar) && scalar != "?" && scalar != "#" {
            cleaned.append(scalar)
        }
        let joined = String(cleaned)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { idLike(String($0)) ? "*" : String($0) }
            .joined(separator: "/")
        var cut = prefixUTF16(joined, maxNameUnits)
        while cut.hasSuffix("/") { cut.removeLast() }
        return cut
    }

    /// `app/<name>`, or nil when the name is empty.
    static func key(_ raw: String) -> String? {
        let name = name(raw)
        return name.isEmpty ? nil : prefix + name
    }

    static func isKey(_ value: String) -> Bool {
        guard value.hasPrefix(prefix) else { return false }
        let name = String(value.dropFirst(prefix.count))
        return !name.isEmpty && value.utf16.count <= maxKeyUnits && self.name(name) == name
    }

    /// `Checkout` of `app/Checkout`.
    static func nameOfKey(_ key: String) -> String {
        key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
    }

    /// What a rule's URL rule tests for a screen (`screenTarget`).
    static func target(_ keyOrName: String) -> UrlTarget {
        let name = nameOfKey(keyOrName)
        return UrlTarget(full: name, path: "/" + name)
    }

    // MARK: - JavaScript's string semantics

    /// JavaScript's `\s` (and the set `trim()` removes): ECMAScript
    /// WhiteSpace and LineTerminator. Unlike `Character.isWhitespace` it
    /// leaves out U+0085 and U+180E.
    static func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09 ... 0x0D, 0x20, 0xA0, 0x1680, 0x2000 ... 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    /// `stripControl`: code units ≤ 0x1F and 0x7F.
    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || scalar.value == 0x7F
    }

    static func trimJS(_ value: String) -> String {
        let scalars = Array(value.unicodeScalars)
        guard let first = scalars.firstIndex(where: { !isJSWhitespace($0) }),
              let last = scalars.lastIndex(where: { !isJSWhitespace($0) })
        else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[first ... last])
        return String(view)
    }

    /// Every run of `\s` replaced by `replacement`.
    static func collapseWhitespace(_ value: String, with replacement: String) -> String {
        var out = String.UnicodeScalarView()
        var inRun = false
        for scalar in value.unicodeScalars {
            if isJSWhitespace(scalar) {
                if !inRun { out.append(contentsOf: replacement.unicodeScalars) }
                inRun = true
            } else {
                out.append(scalar)
                inRun = false
            }
        }
        return String(out)
    }

    /// The first `units` UTF-16 code units. A surrogate pair the cut would
    /// split is left out whole (JavaScript keeps half of it, which no JSON
    /// encoder sends faithfully).
    static func prefixUTF16(_ value: String, _ units: Int) -> String {
        guard value.utf16.count > units else { return value }
        var count = 0
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            let width = scalar.value > 0xFFFF ? 2 : 1
            if count + width > units { break }
            out.append(scalar)
            count += width
        }
        return String(out)
    }

    private static func idLike(_ segment: String) -> Bool {
        let units = segment.utf16.count
        if units >= idLikeUnits { return true }
        let ascii = segment.unicodeScalars
        if !ascii.isEmpty, ascii.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) { return true }
        if units >= 16, ascii.allSatisfy(isHex) { return true }
        return isUUID(segment)
    }

    private static func isHex(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30 ... 0x39, 0x41 ... 0x46, 0x61 ... 0x66: return true
        default: return false
        }
    }

    private static func isUUID(_ segment: String) -> Bool {
        let scalars = Array(segment.unicodeScalars)
        guard scalars.count == 36 else { return false }
        for (index, scalar) in scalars.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                if scalar != "-" { return false }
            } else if !isHex(scalar) {
                return false
            }
        }
        return true
    }
}

/// What a URL rule tests (the server's `UrlTarget`).
struct UrlTarget: Equatable {
    let full: String
    let path: String
}

/// `BehaviorUrlRule`: `exact` / `contains` / `regex` test the target,
/// `starts_with` the target or, for a value starting with `/`, its path.
/// Case-insensitive. A regex the device cannot compile matches nothing.
struct UrlRule: Equatable, Decodable {
    enum Match: String, Decodable { case exact, contains, startsWith = "starts_with", regex }

    let match: Match
    let value: String

    static let maxChars = 2048

    func matches(_ target: UrlTarget) -> Bool {
        let full = ScreenKey.prefixUTF16(target.full, Self.maxChars)
        switch match {
        case .regex:
            guard let regex = try? NSRegularExpression(pattern: value, options: [.caseInsensitive]) else { return false }
            return regex.firstMatch(in: full, range: NSRange(full.startIndex..., in: full)) != nil
        case .exact:
            return full.lowercased() == value.lowercased()
        case .contains:
            // As JavaScript's indexOf: an empty value is in every target.
            return value.isEmpty || full.lowercased().range(of: value.lowercased()) != nil
        case .startsWith:
            let v = value.lowercased()
            return v.hasPrefix("/") ? target.path.lowercased().hasPrefix(v) : full.lowercased().hasPrefix(v)
        }
    }
}
