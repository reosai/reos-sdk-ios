import UIKit

protocol ModalWebViewControllerDelegate: AnyObject {
    func modalUserDismissed()
    func modalDismissAttempted()
    func modalDetentChanged(height: Double)
    func modalContextChanged()
}

/// Sheet (`UISheetPresentationController`, medium and large detents) or
/// fullscreen. The web content sits inside the safe area; the background
/// colour fills the margins.
final class ModalWebViewController: UIViewController {
    weak var presentationDelegate: ModalWebViewControllerDelegate?

    private let content: UIView
    private var request: PresentationRequest
    private var look: NativeFrame

    init(content: UIView, request: PresentationRequest, look: NativeFrame) {
        self.content = content
        self.request = request
        self.look = look
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = request.style == .fullscreen ? .fullScreen : .pageSheet
        if request.style == .sheet, let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.selectedDetentIdentifier = .large
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = look.radius
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            sheet.delegate = self
        } else {
            presentationController?.delegate = self
        }
        isModalInPresentation = !request.dismissible
        // What the system draws on the page's color: the grabber, the keyboard.
        overrideUserInterfaceStyle = interfaceStyle
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = background
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            content.topAnchor.constraint(equalTo: guide.topAnchor),
            // Above the keyboard: the page gets shorter, so what it keeps at
            // its bottom (Send, Next) stays in reach while someone types.
            // Without a keyboard this is the safe area's bottom.
            content.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    /// Same style, new options.
    func configure(_ next: PresentationRequest, look: NativeFrame) {
        request = next
        self.look = look
        isModalInPresentation = !next.dismissible
        overrideUserInterfaceStyle = interfaceStyle
        if next.style == .sheet { sheetPresentationController?.preferredCornerRadius = look.radius }
        if isViewLoaded { view.backgroundColor = background }
        setNeedsStatusBarAppearanceUpdate()
    }

    private var background: UIColor {
        request.backgroundColor ?? look.background(request.style)
    }

    /// A color the page named for this style counts before the frame's.
    private var interfaceStyle: UIUserInterfaceStyle {
        guard let named = request.backgroundColor else { return look.interfaceStyle(request.style) }
        return named.reosIsLight ? .light : .dark
    }

    /// Full screen the page's color is under the status bar.
    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard request.style == .fullscreen else { return super.preferredStatusBarStyle }
        switch interfaceStyle {
        case .light: return .darkContent
        case .dark: return .lightContent
        default: return .default
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.presentationDelegate?.modalContextChanged() }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        presentationDelegate?.modalContextChanged()
    }
}

extension ModalWebViewController: UISheetPresentationControllerDelegate {
    func presentationControllerDidDismiss(_: UIPresentationController) {
        presentationDelegate?.modalUserDismissed()
    }

    func presentationControllerDidAttemptToDismiss(_: UIPresentationController) {
        presentationDelegate?.modalDismissAttempted()
    }

    func sheetPresentationControllerDidChangeSelectedDetentIdentifier(_: UISheetPresentationController) {
        // The new detent's height is known once the sheet has laid out.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isViewLoaded else { return }
            self.presentationDelegate?.modalDetentChanged(height: Double(self.content.bounds.height))
        }
    }
}
