import UIKit

protocol PresentationControllerDelegate: AnyObject {
    /// The user swiped a dismissible sheet away.
    func presentationUserDismissed()
    /// The user tried to dismiss a sheet the page made non-dismissible.
    func presentationDismissAttempted()
    /// The user dragged the sheet to another detent.
    func presentationChanged(style: PresentationStyle, height: Double?)
    func presentationPillTapped()
    /// Rotation, size class, colour scheme or safe area changed.
    func presentationContextChanged()
}

/// What `setPresentation` asks for.
struct PresentationRequest: Equatable {
    var style: PresentationStyle
    var height: Double?
    var dismissible: Bool
    var backgroundColor: UIColor?
    var pill: PillContent?
    var labels = PageLabels()

    static func initial(_ style: PresentationStyle) -> PresentationRequest {
        PresentationRequest(style: style, height: nil, dismissible: true, backgroundColor: nil, pill: nil)
    }
}

/// What native says around a page that does not load (`labels`), in the
/// participant's language once a page sent them.
struct PageLabels: Equatable {
    var close = "Close"
    var failed = "Something went wrong. Please try again."
    var retry = "Try again"

    /// Keeps what it has for a label the page left out.
    mutating func take(_ given: [String: Any]) {
        func text(_ key: String) -> String? {
            given.string(key).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
        }
        close = text("close") ?? close
        failed = text("failed") ?? failed
        retry = text("retry") ?? retry
    }
}

struct PillContent: Equatable {
    let label: String
    let accessibilityLabel: String?
}

/// Hosts the SDK's web content in an SDK-owned `UIWindow` on the active
/// foreground scene, so the host's view controller hierarchy is never
/// touched. Sheet and fullscreen are modal presentations from the
/// window's root; overlay and hidden live in the root view of a pass-through
/// window, so taps outside the card reach the app. Main thread only.
final class PresentationController: NSObject {
    static let overlayDefaultHeight: CGFloat = 280

    weak var delegate: PresentationControllerDelegate?

    let content: UIView
    private(set) var request: PresentationRequest
    /// The look what is around the page is drawn in.
    private(set) var look: NativeFrame
    private(set) var window: PresentationWindow?
    private var root: PresentationRootViewController?
    private var modal: ModalWebViewController?
    private let overlayCard = OverlayCardView()
    private let pill = PillButton()
    private weak var previousKeyWindow: UIWindow?
    private var transitioning = false
    /// While an app recording runs its own pill carries the page's task line
    /// (it must stay on screen for the whole capture), so this one hides.
    private(set) var pillSuppressed = false

    init(content: UIView, initialStyle: PresentationStyle, look: NativeFrame = .own) {
        self.content = content
        self.look = look
        request = .initial(initialStyle)
        super.init()
        pill.addTarget(self, action: #selector(pillTapped), for: .touchUpInside)
    }

    var isShowing: Bool { window != nil }
    var style: PresentationStyle { request.style }

    // MARK: - Showing

    /// Creates the window and shows the content. False when there is no
    /// foreground scene to show it on.
    @discardableResult
    func show(animated: Bool) -> Bool {
        guard window == nil else { return true }
        guard let scene = Self.foregroundScene() else { return false }
        let window = PresentationWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level.normal + 1
        window.backgroundColor = .clear
        let root = PresentationRootViewController()
        root.onContextChange = { [weak self] in self?.delegate?.presentationContextChanged() }
        window.rootViewController = root
        previousKeyWindow = scene.windows.first { $0.isKeyWindow && !($0 is PresentationWindow) }
        self.window = window
        self.root = root
        window.isHidden = false
        attach(request, animated: animated, completion: nil)
        return true
    }

    /// Applies a `setPresentation`; returns the resulting style.
    func apply(_ next: PresentationRequest, animated: Bool) -> PresentationStyle {
        let previous = request
        request = next
        guard window != nil else { return next.style }
        // The move under way ends in `request`, whatever it is by then: a
        // second one would present the content twice and leave it blank.
        guard !transitioning else { return next.style }
        let wasModal = previous.style.isModal
        if wasModal, next.style.isModal, previous.style == next.style {
            modal?.configure(next, look: look)
            return next.style
        }
        if !wasModal, !next.style.isModal {
            layoutInRoot(next, animated: animated)
            return next.style
        }
        // Moving between a modal and the root, or between two modal styles.
        transitioning = true
        detach(animated: animated) { [weak self] in
            guard let self else { return }
            self.transitioning = false
            self.attach(self.request, animated: animated, completion: nil)
        }
        return next.style
    }

    /// The page said how it looks: what is around it follows, where it is.
    func restyle(_ next: NativeFrame) {
        look = next
        // The frame names the page's color too.
        request.backgroundColor = nil
        guard window != nil, !transitioning else { return }
        if request.style.isModal {
            modal?.configure(request, look: next)
        } else {
            layoutInRoot(request, animated: false)
        }
    }

    /// Dismisses everything and removes the window.
    func dismiss(animated: Bool, completion: @escaping () -> Void) {
        guard window != nil else {
            completion()
            return
        }
        detach(animated: animated) { [weak self] in
            self?.tearDownWindow()
            completion()
        }
    }

    /// Hides the hidden-style pill while a recording shows its own.
    func setPillSuppressed(_ suppressed: Bool) {
        guard suppressed != pillSuppressed else { return }
        pillSuppressed = suppressed
        if window != nil, !request.style.isModal { layoutInRoot(request, animated: false) }
    }

    // MARK: - Attach / detach

    private func attach(_ request: PresentationRequest, animated: Bool, completion: (() -> Void)?) {
        guard let root, let window else { return }
        if request.style.isModal {
            window.makeKeyAndVisible()
            let modal = ModalWebViewController(content: content, request: request, look: look)
            modal.presentationDelegate = self
            self.modal = modal
            root.present(modal, animated: animated, completion: completion)
        } else {
            layoutInRoot(request, animated: animated)
            completion?()
        }
    }

    private func detach(animated: Bool, completion: @escaping () -> Void) {
        pill.removeFromSuperview()
        if let modal, modal.presentingViewController != nil {
            self.modal = nil
            modal.dismiss(animated: animated) {
                completion()
            }
            return
        }
        modal = nil
        guard overlayCard.superview != nil, animated else {
            overlayCard.removeFromSuperview()
            completion()
            return
        }
        UIView.animate(withDuration: 0.2, animations: {
            self.overlayCard.alpha = 0
        }, completion: { _ in
            self.overlayCard.removeFromSuperview()
            self.overlayCard.alpha = 1
            completion()
        })
    }

    /// Overlay: a card at the bottom of the safe area. Hidden: the same
    /// content kept alive just below the screen, plus the pill when the page
    /// gave it a label.
    private func layoutInRoot(_ request: PresentationRequest, animated: Bool) {
        guard let root, let view = root.view as UIView? else { return }
        if overlayCard.superview !== view {
            overlayCard.removeFromSuperview()
            view.addSubview(overlayCard)
        }
        // Hidden, the page keeps the whole screen's size.
        let border = request.style == .hidden ? 0 : look.borderWidth
        overlayCard.setContent(content)
        overlayCard.style(look, background: request.backgroundColor, border: border)
        NSLayoutConstraint.deactivate(overlayCard.positionConstraints)

        let guide = view.safeAreaLayoutGuide
        var constraints: [NSLayoutConstraint]
        switch request.style {
        case .hidden:
            overlayCard.isUserInteractionEnabled = false
            constraints = [
                overlayCard.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                overlayCard.widthAnchor.constraint(equalTo: view.widthAnchor),
                overlayCard.topAnchor.constraint(equalTo: view.bottomAnchor, constant: 1),
                overlayCard.heightAnchor.constraint(equalTo: view.heightAnchor),
            ]
        default:
            overlayCard.isUserInteractionEnabled = true
            // The page asked for its own height: the border comes on top of it.
            let page = Self.overlayHeight(requested: request.height, screenHeight: view.bounds.height)
            let height = page + 2 * border
            let margin = look.margin
            constraints = [
                overlayCard.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: margin),
                overlayCard.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -margin),
                overlayCard.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -margin),
                overlayCard.heightAnchor.constraint(equalToConstant: height),
            ]
        }
        overlayCard.positionConstraints = constraints
        NSLayoutConstraint.activate(constraints)

        if request.style == .hidden, !pillSuppressed, let content = request.pill {
            pill.setContent(content, look: look)
            if pill.superview !== view {
                view.addSubview(pill)
                NSLayoutConstraint.activate([
                    pill.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
                    pill.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
                ])
            }
        } else {
            pill.removeFromSuperview()
        }

        if animated {
            UIView.animate(withDuration: 0.25) { view.layoutIfNeeded() }
        } else {
            view.layoutIfNeeded()
        }
    }

    /// Overlay height in points, clamped to half the screen.
    static func overlayHeight(requested: Double?, screenHeight: CGFloat) -> CGFloat {
        let half = max(1, screenHeight / 2)
        guard let requested, requested.isFinite, requested > 0 else { return min(overlayDefaultHeight, half) }
        return min(CGFloat(requested), half)
    }

    private func tearDownWindow() {
        overlayCard.removeFromSuperview()
        pill.removeFromSuperview()
        content.removeFromSuperview()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        root = nil
        modal = nil
        if let previous = previousKeyWindow, previous.windowScene != nil, !previous.isHidden {
            previous.makeKey()
        }
    }

    @objc private func pillTapped() {
        delegate?.presentationPillTapped()
    }

    /// The scene the user is looking at.
    static func foregroundScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
    }

    /// The host's window the user sees, never the SDK's own.
    static func hostWindow() -> UIWindow? {
        guard let scene = foregroundScene() else { return nil }
        let candidates = scene.windows.filter { !($0 is PresentationWindow) && !$0.isHidden }
        return candidates.first { $0.isKeyWindow } ?? candidates.last { $0.windowLevel == .normal } ?? candidates.first
    }
}

extension PresentationController: ModalWebViewControllerDelegate {
    func modalUserDismissed() {
        guard !transitioning else { return }
        modal = nil
        delegate?.presentationUserDismissed()
    }

    func modalDismissAttempted() {
        delegate?.presentationDismissAttempted()
    }

    func modalDetentChanged(height: Double) {
        delegate?.presentationChanged(style: .sheet, height: height)
    }

    func modalContextChanged() {
        delegate?.presentationContextChanged()
    }
}

extension PresentationStyle {
    var isModal: Bool { self == .sheet || self == .fullscreen }
}

/// Passes touches that land on nothing of ours through to the app.
final class PresentationWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === self || hit === rootViewController?.view { return nil }
        return hit
    }
}

final class PresentationRootViewController: UIViewController {
    var onContextChange: (() -> Void)?

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        self.view = view
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.onContextChange?() }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        onContextChange?()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        onContextChange?()
    }
}

/// The overlay card, the web content inside.
final class OverlayCardView: UIView {
    var positionConstraints: [NSLayoutConstraint] = []
    private let clip = UIView()
    private var insets: [NSLayoutConstraint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        layer.shadowColor = UIColor.black.cgColor
        clip.translatesAutoresizingMaskIntoConstraints = false
        clip.layer.cornerCurve = .continuous
        clip.clipsToBounds = true
        addSubview(clip)
        NSLayoutConstraint.activate([
            clip.leadingAnchor.constraint(equalTo: leadingAnchor),
            clip.trailingAnchor.constraint(equalTo: trailingAnchor),
            clip.topAnchor.constraint(equalTo: topAnchor),
            clip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func style(_ look: NativeFrame, background: UIColor?, border: CGFloat) {
        clip.backgroundColor = background ?? look.surface
        clip.layer.cornerRadius = look.radius ?? 16
        // Drawn over the page, which is moved in by as much.
        clip.layer.borderWidth = border
        clip.layer.borderColor = look.borderColor.cgColor
        for (index, inset) in insets.enumerated() { inset.constant = index < 2 ? border : -border }
        switch look.shadow {
        case .none:
            layer.shadowOpacity = 0
        case .soft:
            layer.shadowOpacity = 0.18
            layer.shadowRadius = 16
            layer.shadowOffset = CGSize(width: 0, height: 4)
        case .strong:
            layer.shadowOpacity = 0.4
            layer.shadowRadius = 28
            layer.shadowOffset = CGSize(width: 0, height: 10)
        }
    }

    func setContent(_ content: UIView) {
        guard content.superview !== clip else { return }
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(content)
        insets = [
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ]
        NSLayoutConstraint.activate(insets)
    }
}

extension UIButton.Configuration {
    /// The fill, the label's color and the corners of the look's main button.
    mutating func look(_ look: NativeFrame) {
        baseBackgroundColor = look.button
        baseForegroundColor = look.buttonText
        if look.buttonRadius >= NativeFrame.pillRadius {
            cornerStyle = .capsule
        } else {
            cornerStyle = .fixed
            background.cornerRadius = look.buttonRadius
        }
    }
}

/// The native pill shown while the page is hidden.
final class PillButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        var config = UIButton.Configuration.filled()
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18)
        config.titleLineBreakMode = .byTruncatingTail
        configuration = config
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func setContent(_ content: PillContent, look: NativeFrame) {
        var config = configuration ?? .filled()
        config.look(look)
        var title = AttributedString(content.label)
        title.font = UIFont.preferredFont(forTextStyle: .subheadline)
        config.attributedTitle = title
        configuration = config
        accessibilityLabel = content.accessibilityLabel ?? content.label
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: min(size.width, 320), height: max(size.height, 44))
    }
}
