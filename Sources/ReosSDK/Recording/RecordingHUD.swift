import AVFoundation
import UIKit

/// What the recording overlay shows. Labels arrive already translated;
/// nothing here is product copy of its own.
struct RecordingHUDContent: Equatable {
    /// Accessibility label of the recording status ("Recording").
    var recordingLabel: String
    /// Accessibility label of the stop button.
    var stopLabel: String
    /// The page's task line (`setPresentation` pill), if any.
    var task: PillContent?
}

protocol RecordingHUDDelegate: AnyObject {
    func hudStopTapped()
    /// The task line was tapped (only shown when the page gave one).
    func hudTaskTapped()
}

/// The recording pill (a dot, timer, the page's task line, stop) and the
/// camera bubble, in an SDK-owned pass-through window above everything the
/// SDK presents, so the page cannot hide it: the pill is on screen for the
/// whole capture. Both are in the recording, like any window of
/// the app. Main thread only.
final class RecordingHUD {
    weak var delegate: RecordingHUDDelegate?

    private var window: PresentationWindow?
    private let pill = RecordingPill()
    private var bubble: CameraBubbleView?
    private var startedAt: CFTimeInterval?
    private var accumulated: TimeInterval = 0
    private var clock: Timer?

    init() {
        pill.onStop = { [weak self] in self?.delegate?.hudStopTapped() }
        pill.onTask = { [weak self] in self?.delegate?.hudTaskTapped() }
    }

    var isShowing: Bool { window != nil }

    /// Shows the pill (and the bubble for `camera`). False without a scene.
    @discardableResult
    func show(content: RecordingHUDContent, camera: CameraCapture?) -> Bool {
        guard window == nil else {
            update(content)
            return true
        }
        guard let scene = PresentationController.foregroundScene() else { return false }
        let window = PresentationWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level.normal + 2
        window.backgroundColor = .clear
        let root = PresentationRootViewController()
        window.rootViewController = root
        window.isHidden = false
        self.window = window

        let view = root.view!
        view.addSubview(pill)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            pill.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 12),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -12),
        ])
        if let camera {
            let bubble = CameraBubbleView(session: camera.session)
            view.addSubview(bubble)
            self.bubble = bubble
            view.layoutIfNeeded()
            bubble.placeInitially(in: view)
        }
        update(content)
        tick()
        clock = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        return true
    }

    func style(_ frame: NativeFrame) {
        pill.style(frame)
    }

    func update(_ content: RecordingHUDContent) {
        pill.setContent(content)
    }

    /// The timer runs while capture runs (not in the background).
    func setRunning(_ running: Bool) {
        if running, startedAt == nil {
            startedAt = CACurrentMediaTime()
        } else if !running, let startedAt {
            accumulated += CACurrentMediaTime() - startedAt
            self.startedAt = nil
        }
        tick()
    }

    var elapsed: TimeInterval {
        accumulated + (startedAt.map { CACurrentMediaTime() - $0 } ?? 0)
    }

    func hide() {
        clock?.invalidate()
        clock = nil
        bubble?.removeFromSuperview()
        bubble = nil
        pill.removeFromSuperview()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private func tick() {
        pill.setElapsed(elapsed)
    }
}

/// Dot, timer, optional task line, stop button.
final class RecordingPill: UIView {
    var onStop: (() -> Void)?
    var onTask: (() -> Void)?

    private let dot = UIView()
    private let time = UILabel()
    private let task = UIButton(type: .system)
    private let stop = WideHitButton(type: .system)
    private let stack = UIStackView()
    private var recordingLabel = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerCurve = .continuous

        dot.layer.cornerRadius = 5
        dot.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
        ])

        time.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        time.isAccessibilityElement = true
        time.accessibilityTraits = [.staticText, .updatesFrequently]

        task.titleLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
        task.titleLabel?.lineBreakMode = .byTruncatingTail
        task.contentHorizontalAlignment = .leading
        task.addTarget(self, action: #selector(taskTapped), for: .touchUpInside)
        task.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        task.isHidden = true

        let symbol = UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        stop.setImage(symbol, for: .normal)
        stop.addTarget(self, action: #selector(stopTapped), for: .touchUpInside)
        stop.imageView?.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            stop.widthAnchor.constraint(equalToConstant: 30),
            stop.heightAnchor.constraint(equalToConstant: 30),
        ])

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        [dot, time, task, stop].forEach(stack.addArrangedSubview)
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            task.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
        ])
        accessibilityElements = [time, task, stop]
        style(.own)
        // Without a task line a tap on the pill stops; the stop
        // button always does.
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(pillTapped)))

        if !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.8, delay: 0, options: [.autoreverse, .repeat, .allowUserInteraction]) {
                self.dot.alpha = 0.35
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func style(_ frame: NativeFrame) {
        backgroundColor = frame.button
        layer.cornerRadius = min(22, frame.buttonRadius)
        dot.backgroundColor = frame.recording
        time.textColor = frame.buttonText
        task.setTitleColor(frame.buttonText, for: .normal)
        stop.tintColor = frame.button
        stop.backgroundColor = frame.buttonText
        stop.layer.cornerRadius = min(15, frame.buttonRadius)
    }

    func setContent(_ content: RecordingHUDContent) {
        recordingLabel = content.recordingLabel
        stop.accessibilityLabel = content.stopLabel
        if let line = content.task {
            task.setTitle(line.label, for: .normal)
            task.accessibilityLabel = line.accessibilityLabel ?? line.label
            task.isHidden = false
        } else {
            task.isHidden = true
        }
    }

    func setElapsed(_ seconds: TimeInterval) {
        let whole = max(0, Int(seconds))
        let text = String(format: "%d:%02d", whole / 60, whole % 60)
        time.text = text
        time.accessibilityLabel = recordingLabel.isEmpty ? text : "\(recordingLabel), \(text)"
    }

    @objc private func taskTapped() { onTask?() }
    @objc private func pillTapped() { if task.isHidden { onStop?() } }
    @objc private func stopTapped() { onStop?() }
}

/// The front camera in a draggable circle. It is a view of the app's own
/// window, so the screen recording carries it: face and screen in one
/// stream.
final class CameraBubbleView: UIView {
    static let diameter: CGFloat = 104
    private let preview: AVCaptureVideoPreviewLayer
    private var positioned = false

    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        preview.videoGravity = .resizeAspectFill
        preview.frame = bounds
        layer.addSublayer(preview)
        layer.cornerRadius = Self.diameter / 2
        layer.masksToBounds = true
        layer.borderWidth = 2
        layer.borderColor = UIColor.white.cgColor
        backgroundColor = .black
        isAccessibilityElement = false
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        preview.frame = bounds
    }

    func placeInitially(in container: UIView) {
        let safe = container.bounds.inset(by: container.safeAreaInsets).insetBy(dx: 12, dy: 12)
        center = CGPoint(x: safe.maxX - Self.diameter / 2, y: safe.maxY - Self.diameter / 2 - 60)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let translation = gesture.translation(in: container)
        center = CGPoint(x: center.x + translation.x, y: center.y + translation.y)
        gesture.setTranslation(.zero, in: container)
        guard gesture.state == .ended || gesture.state == .cancelled else { return }
        // Settle against the nearer side, inside the safe area.
        let safe = container.bounds.inset(by: container.safeAreaInsets).insetBy(dx: 12, dy: 12)
        let half = Self.diameter / 2
        let x = center.x < container.bounds.midX ? safe.minX + half : safe.maxX - half
        let y = min(max(center.y, safe.minY + half), safe.maxY - half)
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25) {
            self.center = CGPoint(x: x, y: y)
        }
    }
}

/// The front camera for the bubble: an `AVCaptureSession` with a preview
/// layer, no outputs (the screen recording carries what it shows). Chosen
/// over ReplayKit's `cameraPreviewView`, which is documented for
/// `startRecording`, not `startCapture`; a session of our own is available
/// deterministically and restarts after the background on its own terms.
/// Main thread, with session work on its own queue.
final class CameraCapture {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "ai.reos.sdk.recording.camera")
    private var observers: [NSObjectProtocol] = []
    private let running = Locked(false)

    /// False when there is no front camera to use.
    func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device)
        else { return false }
        session.beginConfiguration()
        if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        session.commitConfiguration()
        // The camera stops in the background (system policy); start it again
        // on return, only when it is really not running.
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.start()
        })
        return true
    }

    var isRunning: Bool { running.read { $0 } }

    func start() {
        queue.async {
            if !self.session.isRunning { self.session.startRunning() }
            self.running.write { $0 = self.session.isRunning }
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.running.write { $0 = false }
        }
    }
}

/// A 30 pt button that takes touches over the 44 pt target the HIG asks for.
final class WideHitButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -7, dy: -7).contains(point)
    }
}
