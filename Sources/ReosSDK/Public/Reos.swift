import Foundation

/// The Reos SDK. Every call returns at once, is safe from any thread, and
/// never throws or crashes into the app: an internal error turns the SDK off
/// for the rest of the process and logs once. Until something is due or
/// `showFeedback()` is called the SDK makes one small request at launch and
/// queues `track` calls; nothing else runs.
public enum Reos {
    /// Call once at launch (`application(_:didFinishLaunchingWithOptions:)`).
    /// Does no I/O on the calling thread. The first call wins.
    public static func configure(publishableKey: String, options: ReosOptions = ReosOptions()) {
        guarded { ReosCore.shared.configure(publishableKey: publishableKey, options: options) }
    }

    /// Names the signed-in user. `userHash` is `HMAC-SHA256(identitySecret, userId)`
    /// in lowercase hex, computed on your backend; without it the user stays
    /// unverified (feedback and unpaid studies only). Traits replace the stored
    /// set when given. Safe to call on every launch: an unchanged identity
    /// sends nothing.
    public static func identify(userId: String, traits: [String: ReosValue] = [:], userHash: String? = nil) {
        guarded { ReosCore.shared.identify(userId: userId, traits: traits, userHash: userHash) }
    }

    /// Call on sign-out: forgets the user, starts a new anonymous device and
    /// closes anything Reos is showing.
    public static func reset() {
        guarded { ReosCore.shared.reset() }
    }

    /// Records an event. Only events an in-app study listens for leave the
    /// device; the rest are dropped locally.
    public static func track(_ event: String, properties: [String: ReosValue] = [:]) {
        guarded { ReosCore.shared.track(event, properties: properties) }
    }

    /// Opens the feedback sheet with a screenshot of the current screen.
    public static func showFeedback() {
        guarded { ReosCore.shared.showFeedback() }
    }

    /// The language Reos pages use. nil follows the app.
    public static func setLocale(_ locale: Locale?) {
        guarded { ReosCore.shared.setLocale(locale) }
    }

    /// How everything Reos shows looks from now on, over the channel's Look
    /// settings in Reos; nil goes back to those. Anything open follows at once.
    public static func setLook(_ look: ReosLook?) {
        guarded { ReosCore.shared.setLook(look) }
    }

    /// While true, every prompt Reos wants to show is dropped (for example
    /// during checkout).
    public static func setPromptsPaused(_ paused: Bool) {
        guarded { ReosCore.shared.setPromptsPaused(paused) }
    }

    /// Consent for session replay and heatmaps, for this process (the SDK
    /// stores none: call it on every launch). `true` lets capture run where
    /// the channel or `ReosOptions.captureConsent` waits for it; `false`
    /// stops it, discards a clip being recorded and captures nothing more
    /// until `true`.
    public static func setConsent(capture: Bool) {
        guarded { ReosCore.shared.setCaptureConsent(capture) }
    }

    /// Names the screen on show, for session replays and heatmaps (for
    /// example from SwiftUI's `onAppear`). Without it a screen is named by
    /// its view controller's type; a name holds until the visible view
    /// controller changes or the next call.
    public static func screen(_ name: String) {
        guarded { ReosCore.shared.screen(name) }
    }

    /// For the React Native and Flutter wrappers only: names the screen on
    /// show and every one after it until the next call, whatever view
    /// controller is visible (their navigation is not in view controllers).
    @_spi(ReosWrapper)
    public static func wrapperScreen(_ name: String) {
        guarded { ReosCore.shared.screen(name, untilReplaced: true) }
    }

    /// Held weakly. Called on the main thread.
    public static var delegate: ReosDelegate? {
        get { delegateBox.read { $0.value } }
        set { delegateBox.write { $0.value = newValue } }
    }

    private static let delegateBox = Locked(WeakDelegate())

    private struct WeakDelegate {
        weak var value: ReosDelegate?
    }

    private static func guarded(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            ReosCore.shared.fail("internal error (\(type(of: error)))")
        }
    }
}
