import Foundation

/// The one origin that gets the bridge and the REST API.
struct EnvironmentOrigin: Equatable {
    let scheme: String
    let host: String
    /// Explicit port, nil for the scheme's default.
    let port: Int?

    static let production = EnvironmentOrigin(scheme: "https", host: "www.reos.ai", port: nil)
    static let staging = EnvironmentOrigin(scheme: "https", host: "staging.reoslab.com", port: nil)

    /// nil when a custom URL is not an allowed debug origin.
    static func resolve(_ environment: ReosEnvironment) -> EnvironmentOrigin? {
        switch environment {
        case .production: return .production
        case .staging: return .staging
        case let .custom(url): return custom(url)
        }
    }

    static func custom(_ url: URL) -> EnvironmentOrigin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty
        else { return nil }
        if let port = components.port, !(1 ... 65535).contains(port) { return nil }
        switch scheme {
        case "https":
            break
        case "http":
            guard isLocalDevelopmentHost(host) else { return nil }
        default:
            return nil
        }
        let port = components.port.flatMap { $0 == defaultPort(scheme) ? nil : $0 }
        return EnvironmentOrigin(scheme: scheme, host: host, port: port)
    }

    /// `localhost`, `127.0.0.1`, the Android emulator's host alias and RFC 1918.
    static func isLocalDevelopmentHost(_ host: String) -> Bool {
        if host == "localhost" || host == "127.0.0.1" || host == "10.0.2.2" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCIIDigit), let value = Int(part), value <= 255 else {
                return false
            }
            octets.append(value)
        }
        switch (octets[0], octets[1]) {
        case (10, _): return true
        case (172, 16 ... 31): return true
        case (192, 168): return true
        default: return false
        }
    }

    static func defaultPort(_ scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    var isDebugOrigin: Bool { self != .production && self != .staging }

    var url: URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        // A URLComponents built from a validated scheme and host always yields a URL.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    var apiBase: URL { url.appendingPathComponent("api/sdk/v1") }

    /// Same scheme, host and effective port.
    func matches(scheme otherScheme: String?, host otherHost: String?, port otherPort: Int?) -> Bool {
        guard let otherScheme = otherScheme?.lowercased(), let otherHost = otherHost?.lowercased() else { return false }
        guard otherScheme == scheme, otherHost == host else { return false }
        let effective = port ?? Self.defaultPort(scheme)
        let otherEffective = (otherPort == nil || otherPort == 0) ? Self.defaultPort(otherScheme) : otherPort
        return effective == otherEffective
    }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        return matches(scheme: url.scheme, host: url.host, port: url.port)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
