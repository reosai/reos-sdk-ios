import Foundation

/// Only the environment origin loads in the main
/// frame; a link the user taps elsewhere opens outside; everything else is
/// cancelled. Pure, so every row of the table is a unit test.
enum NavigationDecision: Equatable {
    case allow
    case cancel
    case openExternally(URL)
}

enum NavigationPolicy {
    /// - Parameters:
    ///   - isMainFrame: true for the main frame and for `window.open` /
    ///     `target=_blank` (no target frame), which are treated as main frame.
    ///   - userGesture: the navigation came from a user's tap (iOS exposes this
    ///     as `navigationType == .linkActivated` / `.formSubmitted`).
    static func decide(url: URL?, isMainFrame: Bool, userGesture: Bool, origin: EnvironmentOrigin) -> NavigationDecision {
        guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
        guard isMainFrame else {
            // Subframes (Figma, Stripe, Turnstile) never reach the bridge.
            switch scheme {
            case "https": return .allow
            case "about": return url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc" ? .allow : .cancel
            default: return .cancel
            }
        }
        if (scheme == "https" || scheme == "http"), origin.contains(url) { return .allow }
        guard userGesture else { return .cancel }
        switch scheme {
        case "https", "http", "mailto", "tel":
            return .openExternally(url)
        default:
            return .cancel
        }
    }

    /// `openExternalURL` accepts https, mailto and tel only.
    static func isExternalURLAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "https": return url.host?.isEmpty == false
        case "mailto", "tel": return true
        default: return false
        }
    }
}
