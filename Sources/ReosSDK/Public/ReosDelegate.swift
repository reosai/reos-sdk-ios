import Foundation

/// What opened a presentation.
public enum ReosSource: Equatable {
    /// `Reos.showFeedback()`.
    case feedback
    /// The user shook the device.
    case shake
    /// Reos decided something is due (an in-app study prompt).
    case present
}

public struct ReosPresentationInfo: Equatable {
    /// The impression id for `.present`, nil otherwise.
    public let id: String?
    public let source: ReosSource

    public init(id: String?, source: ReosSource) {
        self.id = id
        self.source = source
    }
}

public enum ReosDismissReason: Equatable {
    /// The page closed itself (done, declined, or the user tapped its close button).
    case page
    /// The user swiped the sheet away.
    case userSwipe
    /// The app or the SDK closed it (`reset()`, the SDK turned off).
    case host
    /// The page failed to load or reported an error.
    case error
}

/// Every method is optional and called on the main thread.
public protocol ReosDelegate: AnyObject {
    /// Return false to drop a presentation the SDK is about to show (a prompt
    /// or a shake). Not asked for `showFeedback()`, which the app called itself.
    func reosShouldPresent(_ info: ReosPresentationInfo) -> Bool
    func reosDidPresent(_ info: ReosPresentationInfo)
    func reosDidDismiss(_ info: ReosPresentationInfo, reason: ReosDismissReason)
    func reosDidSubmitFeedback()
    func reosDidCompleteStudy(studyId: String)
}

public extension ReosDelegate {
    func reosShouldPresent(_ info: ReosPresentationInfo) -> Bool { true }
    func reosDidPresent(_ info: ReosPresentationInfo) {}
    func reosDidDismiss(_ info: ReosPresentationInfo, reason: ReosDismissReason) {}
    func reosDidSubmitFeedback() {}
    func reosDidCompleteStudy(studyId: String) {}
}
