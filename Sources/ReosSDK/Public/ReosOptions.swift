import Foundation

/// Where the SDK talks to. Production serves both regions; the publishable
/// key's prefix routes a request to its region at the edge.
public enum ReosEnvironment: Equatable {
    /// `https://www.reos.ai`
    case production
    /// `https://staging.reoslab.com` (behind Cloudflare Access: reachable from
    /// allowlisted networks only).
    case staging
    /// A debug origin: any `https://` origin, or `http://` for `localhost`,
    /// `127.0.0.1`, `10.0.2.2` and private (RFC 1918) addresses. Only the
    /// scheme, host and port are used. Logs a warning on every launch.
    case custom(URL)
}

/// How much the SDK logs to the unified log (subsystem `ai.reos.sdk`).
public enum ReosLogLevel: Int, Comparable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3
    case none = 4

    public static func < (lhs: ReosLogLevel, rhs: ReosLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// The cross-platform wrapper the SDK runs under (React Native, Flutter),
/// sent to Reos with every launch and in the `X-Reos-Sdk` header. Set by
/// the wrappers only; apps leave `ReosOptions.wrapper` nil.
public struct ReosWrapper: Equatable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// Whether session replay and heatmap capture wait for the app's consent.
public enum ReosCaptureConsent: Equatable {
    /// Capture runs as soon as the channel asks for it, unless the channel's
    /// own "Wait for consent" setting is on.
    case notRequired
    /// Nothing is captured until `Reos.setConsent(capture: true)`.
    case wait
}

public struct ReosOptions {
    public var environment: ReosEnvironment = .production
    /// Shaking the device opens feedback. Effective only when the app's
    /// channel in Reos also has shake to report on.
    public var shakeToReport: Bool = true
    /// `.debug` also makes the SDK's web view inspectable in Safari.
    public var logLevel: ReosLogLevel = .warning
    /// Set by the React Native and Flutter wrappers only; apps leave it nil.
    public var wrapper: ReosWrapper?
    /// `.wait`: session replay and heatmaps capture nothing until
    /// `Reos.setConsent(capture: true)`, whatever the channel says.
    public var captureConsent: ReosCaptureConsent = .notRequired

    public init() {}

    public init(
        environment: ReosEnvironment = .production,
        shakeToReport: Bool = true,
        logLevel: ReosLogLevel = .warning,
        wrapper: ReosWrapper? = nil,
        captureConsent: ReosCaptureConsent = .notRequired
    ) {
        self.environment = environment
        self.shakeToReport = shakeToReport
        self.logLevel = logLevel
        self.wrapper = wrapper
        self.captureConsent = captureConsent
    }
}
