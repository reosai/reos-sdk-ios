import Foundation

/// Local checks that mirror the server's, so a
/// bad call is dropped on the device with a debug log instead of costing a
/// request that the server would refuse.
enum Validation {
    private static let keyCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")
    private static let eventCharacters = keyCharacters.union(CharacterSet(charactersIn: ":$"))
    private static let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")

    /// `^reos_pk_(eu|us)_[0-9a-f]{64}$`
    static func isPublishableKey(_ key: String) -> Bool {
        for prefix in ["reos_pk_eu_", "reos_pk_us_"] where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            return rest.count == 64 && rest.unicodeScalars.allSatisfy(hexCharacters.contains)
        }
        return false
    }

    /// `^[A-Za-z0-9_.:$-]{1,64}$`; names starting `$` are the SDK's own.
    static func isEventName(_ name: String, allowReserved: Bool = false) -> Bool {
        guard (1 ... 64).contains(name.unicodeScalars.count), name.unicodeScalars.allSatisfy(eventCharacters.contains) else {
            return false
        }
        return allowReserved || !name.hasPrefix("$")
    }

    /// `^[A-Za-z0-9_.-]{1,64}$`
    static func isPropKey(_ key: String) -> Bool {
        (1 ... 64).contains(key.unicodeScalars.count) && key.unicodeScalars.allSatisfy(keyCharacters.contains)
    }

    static func isUserId(_ userId: String) -> Bool {
        (1 ... 256).contains(userId.count)
    }

    struct Limits {
        let maxKeys: Int
        let maxBytes: Int
        static let traits = Limits(maxKeys: 50, maxBytes: 8 * 1024)
        static let eventProperties = Limits(maxKeys: 20, maxBytes: 2 * 1024)
    }

    /// Drops keys the server would drop (bad key, string over 256, non-finite
    /// number), keeps the first `maxKeys` by key order, and returns nil for an
    /// empty set or one over `maxBytes` serialised.
    static func sanitize(_ props: Props, limits: Limits) -> Props? {
        var kept: Props = [:]
        var dropped = 0
        for key in props.keys.sorted() {
            guard let value = props[key] else { continue }
            guard isPropKey(key), isValidScalar(value) else {
                dropped += 1
                continue
            }
            guard kept.count < limits.maxKeys else {
                dropped += 1
                continue
            }
            kept[key] = value
        }
        if dropped > 0 { Log.debug("dropped \(dropped) invalid or excess properties") }
        guard !kept.isEmpty else { return nil }
        guard let data = try? APIClient.encoder.encode(kept), data.count <= limits.maxBytes else {
            Log.debug("properties dropped: over \(limits.maxBytes) bytes serialised")
            return nil
        }
        return kept
    }

    private static func isValidScalar(_ value: ReosValue) -> Bool {
        switch value {
        case let .string(s): return s.count <= 256
        case let .double(d): return d.isFinite
        case .int, .bool, .null: return true
        }
    }
}
