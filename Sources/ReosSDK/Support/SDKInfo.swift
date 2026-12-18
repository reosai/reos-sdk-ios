import Foundation

enum SDKInfo {
    static let version = "0.1.0"
    static let bridgeVersion = 1
    static let platform = "ios"

    /// `X-Reos-Sdk` header value: `ios/<semver>`,
    /// then the wrapper's `<name>/<semver>`, space separated.
    static func headerValue(wrapper: ReosWrapper? = nil) -> String {
        let base = "\(platform)/\(version)"
        guard let wrapper else { return base }
        return "\(base) \(wrapper.name)/\(wrapper.version)"
    }

    /// Appended to the web view's user agent. `Mobile/15E148` is the
    /// token WebKit puts there by default, kept so pages still read as mobile.
    static var userAgentApplicationName: String {
        "Mobile/15E148 ReosSDK/\(version) (\(platform); bridge/\(bridgeVersion))"
    }
}
