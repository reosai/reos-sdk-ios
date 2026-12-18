import UIKit

/// The clock of every capture `ts`: Unix ms anchored once per app session, then advanced by
/// the monotonic clock, so a wall-clock change never reorders a clip.
enum CaptureClock {
    private static let anchor: (wall: Double, mono: CFTimeInterval) = (Date().timeIntervalSince1970 * 1000, CACurrentMediaTime())

    static func now() -> Int64 { ms(at: CACurrentMediaTime()) }

    static func ms(at mono: CFTimeInterval) -> Int64 {
        Int64((anchor.wall + (mono - anchor.mono) * 1000).rounded(.down))
    }
}

/// What the engine reports to `BehaviorCapture` (any thread).
enum CaptureInput {
    /// viewport, keyboard, input, change, scroll, app_state.
    case event(NativeEvent)
    /// A new screen: its raw name and key.
    case screen(name: String, key: String, ts: Int64)
    /// A tap, with the window it was in (heatmap device and offsets).
    case tap(NativeEvent, viewport: CGSize)
    case frame(EncodedFrame)
    /// A screen's backdrop for the heatmap.
    case backdrop(jpeg: Data, screenKey: String)
}

/// What the engine is asked to capture.
struct EngineSettings: Equatable {
    struct Backdrop: Equatable {
        let rule: UrlRule
        let device: String
        let masking: MaskingConfig
    }

    /// Frames for the replay buffer or a clip; nil: none.
    var frames: FrameSettings?
    var masking: MaskingConfig = .default
    var backdrop: Backdrop?
    /// `BehaviorCapture.generation`, sent back with every input.
    var generation = 0
}

extension CaptureInput {
    /// The input as it may still be taken after its generation ended: no
    /// pixels, no labels (read under a masking that no longer holds).
    var stale: CaptureInput? {
        switch self {
        case .frame, .backdrop: return nil
        case .screen: return self
        case let .event(event): return .event(event.withoutLabels)
        case let .tap(event, viewport): return .tap(event.withoutLabels, viewport: viewport)
        }
    }
}

extension NativeEvent {
    var withoutLabels: NativeEvent {
        switch self {
        case let .tap(ts, x, y, target, long): return .tap(ts: ts, x: x, y: y, target: target?.withoutLabel, long: long)
        case let .scroll(ts, dy, dx, target): return .scroll(ts: ts, dy: dy, dx: dx, target: target?.withoutLabel)
        case let .input(ts, target): return .input(ts: ts, target: target?.withoutLabel)
        default: return self
        }
    }
}

extension NativeTarget {
    var withoutLabel: NativeTarget {
        var copy = self
        copy.label = nil
        return copy
    }
}

/// The main-thread side of passive capture: a timer at the
/// idle or active frame rate draws masked frames, watches the visible
/// screen, viewport, scrolling and redraws; a touch observer on each app
/// window reports taps; notifications report the keyboard, typing and the
/// app going to the background. Runs only while `BehaviorCapture` has
/// capture on and consent; stopping removes everything it added.
final class CaptureEngine {
    /// A capture over this skips the next one.
    static let frameBudget: CFTimeInterval = 0.008
    /// Active rate from a touch or screen change until this long after.
    static let activeLinger: CFTimeInterval = 2
    /// An unchanged screen still gets a frame this often.
    static let keepAlive: CFTimeInterval = 5
    static let backdropIdle: CFTimeInterval = 2
    static let inputBurst: CFTimeInterval = 1
    static let changeEvery: CFTimeInterval = 0.1
    static let deadWatch: CFTimeInterval = 1.1
    static let encodeQueue = DispatchQueue(label: "ai.reos.sdk.capture.encode", qos: .utility)

    /// An input and the settings generation it was captured under.
    private let output: (CaptureInput, Int) -> Void
    /// Main thread, right after the app's `background` event was emitted.
    var onBackground: (() -> Void)?
    private(set) var settings = EngineSettings()
    private(set) var running = false

    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var watchTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var touchObservers: [ObjectIdentifier: (window: UIWindow?, observer: TouchObserver)] = [:]

    // Screen
    private var currentKey: String?
    private var currentName: String?
    private var currentController: ObjectIdentifier?
    private var appScreen: ScreenClaim?
    private var screenSince: CFTimeInterval = 0

    // Activity
    private var activeUntil: CFTimeInterval = 0
    private var touchesDown = 0
    private var lastTouchAt: CFTimeInterval = -.infinity
    private weak var quietView: UIView?
    private var quietUntil: CFTimeInterval = 0
    private var lastSignature: Int?
    private var lastChangeAt: CFTimeInterval = -.infinity
    private var watchUntil: CFTimeInterval = 0

    // Frames
    private var lastFrameAt: CFTimeInterval = -.infinity
    private var lastFrameSignature: Int?
    private var skipNext = false
    private var frameInFlight = false
    private(set) var stats = (frames: 0, totalCost: 0.0, maxCost: 0.0)

    // Viewport, keyboard, input, scroll
    private var viewport: CGSize?
    private var keyboard: CGRect?
    private var lastInput: [ObjectIdentifier: CFTimeInterval] = [:]
    private weak var scrollView: UIScrollView?
    private var scrollOffset: CGPoint = .zero

    // Backdrops taken this app session, by screen key.
    private var backdropsTaken: Set<String> = []

    init(emit: @escaping (CaptureInput, Int) -> Void) {
        output = emit
    }

    /// Main thread: an input read under the current settings.
    private func emit(_ input: CaptureInput) {
        output(input, settings.generation)
    }

    // MARK: - Control (main thread)

    func update(_ new: EngineSettings) {
        settings = new
        if running { reschedule() }
    }

    func start() {
        guard !running else { return }
        running = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in self?.keyboardChanged(note, visible: true) },
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in self?.keyboardChanged(note, visible: false) },
            center.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main) { [weak self] note in self?.keyboardSettled(note) },
            center.addObserver(forName: UITextField.textDidChangeNotification, object: nil, queue: .main) { [weak self] note in self?.typed(note.object as? UIView) },
            center.addObserver(forName: UITextView.textDidChangeNotification, object: nil, queue: .main) { [weak self] note in self?.typed(note.object as? UIView) },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.appState(background: true) },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.appState(background: false) },
        ]
        viewport = nil
        lastSignature = nil
        activeUntil = CACurrentMediaTime() + Self.activeLinger
        tick()
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        timerInterval = 0
        watchTimer?.invalidate()
        watchTimer = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        for (_, entry) in touchObservers { entry.window?.removeGestureRecognizer(entry.observer) }
        touchObservers.removeAll()
        currentKey = nil
        currentName = nil
        currentController = nil
        keyboard = nil
        scrollView = nil
        lastFrameSignature = nil
    }

    /// `Reos.screen(name)`: names the visible screen until the visible view
    /// controller changes.
    func setScreenName(_ claim: ScreenClaim) {
        appScreen = claim
        if running { checkScreen(now: CACurrentMediaTime()) }
    }

    /// Main thread.
    var appScreenNameForTests: String? { appScreen?.name }

    // MARK: - Timer

    private var wantedInterval: TimeInterval {
        let now = CACurrentMediaTime()
        guard let frames = settings.frames else { return 0.5 }
        let fps = now < activeUntil || touchesDown > 0 ? frames.activeFps : frames.idleFps
        return 1 / max(fps, 0.2)
    }

    private func reschedule() {
        let interval = wantedInterval
        guard timer == nil || abs(interval - timerInterval) > 0.001 else { return }
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = interval * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        timerInterval = interval
    }

    private func tick() {
        guard running else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        let now = CACurrentMediaTime()
        let windows = FrameRenderer.captureWindows()
        attachObservers(windows)
        checkViewport(windows)
        checkScreen(now: now)
        pollScroll()
        if settings.frames != nil {
            captureFrame(windows: windows, now: now)
        } else {
            checkChange(windows: windows, now: now)
        }
        checkBackdrop(windows: windows, now: now)
        reschedule()
    }

    // MARK: - Touches

    private func attachObservers(_ windows: [UIWindow]) {
        let hosts = windows.filter { !($0 is PresentationWindow) }
        touchObservers = touchObservers.filter { $0.value.window != nil }
        for window in hosts where touchObservers[ObjectIdentifier(window)] == nil {
            let observer = TouchObserver()
            observer.onTouchDown = { [weak self] view, window in self?.touchDown(view, window: window) }
            observer.onTap = { [weak self] tap, window in self?.tapped(tap, window: window) }
            observer.onTouchesEnded = { [weak self] in self?.touchesEnded() }
            window.addGestureRecognizer(observer)
            touchObservers[ObjectIdentifier(window)] = (window, observer)
        }
    }

    private func touchDown(_ view: UIView?, window: UIWindow) {
        let now = CACurrentMediaTime()
        touchesDown += 1
        lastTouchAt = now
        activeUntil = now + Self.activeLinger
        // Its own highlight is not the app answering the tap.
        quietView = view.flatMap(interactiveAncestor) ?? view
        quietUntil = .infinity
        if let scroll = enclosingScrollView(view), scroll !== scrollView {
            pollScroll()
            scrollView = scroll
            scrollOffset = scroll.contentOffset
        }
        reschedule()
    }

    private func touchesEnded() {
        touchesDown = 0
        let now = CACurrentMediaTime()
        lastTouchAt = now
        activeUntil = now + Self.activeLinger
        quietUntil = now + 0.3
        pollScroll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.running else { return }
            self.checkScreen(now: CACurrentMediaTime())
        }
    }

    private func tapped(_ tap: TouchObserver.Tap, window: UIWindow) {
        guard running else { return }
        let ts = CaptureClock.now()
        let target = ViewInspector.target(for: tap.view, in: window, masking: settings.masking)
        let x = ViewInspector.round1(tap.point.x + window.frame.minX)
        let y = ViewInspector.round1(tap.point.y + window.frame.minY)
        let size = FrameRenderer.canvas(for: [window]) ?? window.bounds.size
        emit(.tap(.tap(ts: ts, x: x, y: y, target: target, long: tap.long), viewport: size))
        if target?.interactive == true { startWatch() }
    }

    private func interactiveAncestor(_ view: UIView) -> UIView? {
        var current: UIView? = view
        var depth = 0
        while let v = current, depth < 8 {
            if v is UIControl || v is UITableViewCell || v is UICollectionViewCell { return v }
            depth += 1
            current = v.superview
        }
        return nil
    }

    private func enclosingScrollView(_ view: UIView?) -> UIScrollView? {
        var current = view
        while let v = current {
            if let scroll = v as? UIScrollView, scroll.isScrollEnabled, !(scroll is UITextView) { return scroll }
            current = v.superview
        }
        return nil
    }

    private func pollScroll() {
        guard let scroll = scrollView, let window = scroll.window else { return }
        let offset = scroll.contentOffset
        let dy = offset.y - scrollOffset.y
        let dx = offset.x - scrollOffset.x
        guard abs(dy) >= 1 || abs(dx) >= 1 else { return }
        scrollOffset = offset
        var target = NativeTarget(type: .view)
        if let id = scroll.accessibilityIdentifier, !id.isEmpty { target.id = ScreenKey.prefixUTF16(id, NativeTarget.idUnits) }
        target.path = ViewInspector.path(of: scroll, in: window)
        emit(.event(.scroll(ts: CaptureClock.now(), dy: ViewInspector.round1(dy), dx: abs(dx) >= 1 ? ViewInspector.round1(dx) : nil, target: target)))
        activeUntil = CACurrentMediaTime() + Self.activeLinger
    }

    // MARK: - Redraws

    /// After a tap on something interactive: look for a redraw every 100 ms
    /// for a second, so a dead tap can be told from a live one.
    private func startWatch() {
        watchUntil = CACurrentMediaTime() + Self.deadWatch
        guard watchTimer == nil else { return }
        let t = Timer(timeInterval: Self.changeEvery, repeats: true) { [weak self] timer in
            guard let self, self.running else { return timer.invalidate() }
            let now = CACurrentMediaTime()
            self.checkScreen(now: now)
            self.pollScroll()
            self.checkChange(windows: FrameRenderer.captureWindows(), now: now)
            if now > self.watchUntil {
                timer.invalidate()
                self.watchTimer = nil
            }
        }
        RunLoop.main.add(t, forMode: .common)
        watchTimer = t
    }

    private func currentQuiet(_ now: CFTimeInterval) -> UIView? {
        now < quietUntil ? quietView : nil
    }

    @discardableResult
    private func checkChange(windows: [UIWindow], now: CFTimeInterval, signature known: Int? = nil) -> Int {
        let signature = known ?? ViewInspector.signature(windows: windows, quiet: currentQuiet(now))
        if let last = lastSignature, last != signature, now - lastChangeAt >= Self.changeEvery {
            lastChangeAt = now
            emit(.event(.change(ts: CaptureClock.now())))
        }
        lastSignature = signature
        return signature
    }

    // MARK: - Screens, viewport, keyboard, typing, app state

    private func checkScreen(now: CFTimeInterval) {
        guard let visible = ViewInspector.visibleScreen(in: FrameRenderer.captureWindows()) else { return }
        var raw = visible.name
        if let app = appScreen {
            if app.names(visible.controller) {
                raw = app.name
            } else {
                appScreen = nil
            }
        }
        let name = ScreenKey.prefixUTF16(ScreenKey.trimJS(raw), ScreenKey.maxNameUnits)
        guard let key = ScreenKey.key(name) else { return }
        let controller = ObjectIdentifier(visible.controller)
        guard key != currentKey || controller != currentController else { return }
        let changedKey = key != currentKey
        currentController = controller
        guard changedKey else { return }
        currentKey = key
        currentName = name
        screenSince = now
        activeUntil = now + Self.activeLinger
        emit(.screen(name: name, key: key, ts: CaptureClock.now()))
    }

    private func checkViewport(_ windows: [UIWindow]) {
        guard let size = FrameRenderer.canvas(for: windows), size != viewport else { return }
        viewport = size
        emit(.event(.viewport(ts: CaptureClock.now(), w: ViewInspector.round1(size.width), h: ViewInspector.round1(size.height))))
    }

    private func keyboardChanged(_ note: Notification, visible: Bool) {
        guard running else { return }
        if visible {
            let begin = (note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? NSValue)?.cgRectValue
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            // Both ends while it moves in.
            keyboard = [begin, end].compactMap { $0 }.map(toCanvas).reduce(nil) { $0?.union($1) ?? $1 }
        }
        emit(.event(.keyboard(ts: CaptureClock.now(), visible: visible)))
        activeUntil = CACurrentMediaTime() + Self.activeLinger
    }

    private func keyboardSettled(_ note: Notification) {
        guard running, let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let rect = toCanvas(end)
        let bounds = FrameRenderer.canvas(for: FrameRenderer.captureWindows()).map { CGRect(origin: .zero, size: $0) } ?? .zero
        keyboard = rect.intersects(bounds) ? rect : nil
    }

    /// Screen coordinates to the canvas (the foreground scene's space).
    private func toCanvas(_ rect: CGRect) -> CGRect {
        guard let window = FrameRenderer.captureWindows().first, let scene = window.windowScene else { return rect }
        return scene.coordinateSpace.convert(rect, from: scene.screen.coordinateSpace)
    }

    private func typed(_ view: UIView?) {
        guard running, let view, let window = view.window, !(window is PresentationWindow) else { return }
        let now = CACurrentMediaTime()
        let id = ObjectIdentifier(view)
        if let last = lastInput[id], now - last < Self.inputBurst {
            lastInput[id] = now
            return
        }
        lastInput[id] = now
        if lastInput.count > 50 { lastInput = lastInput.filter { now - $0.value < Self.inputBurst } }
        emit(.event(.input(ts: CaptureClock.now(), target: ViewInspector.target(for: view, in: window, masking: settings.masking))))
        activeUntil = now + Self.activeLinger
    }

    private func appState(background: Bool) {
        guard running else { return }
        if background { pollScroll() }
        emit(.event(.appState(ts: CaptureClock.now(), background: background)))
        if background { onBackground?() }
        if !background {
            activeUntil = CACurrentMediaTime() + Self.activeLinger
            lastFrameSignature = nil
            DispatchQueue.main.async { [weak self] in self?.tick() }
        }
    }

    // MARK: - Frames

    private func captureFrame(windows: [UIWindow], now: CFTimeInterval) {
        guard let frames = settings.frames, !frameInFlight else { return }
        if skipNext {
            skipNext = false
            checkChange(windows: windows, now: now)
            return
        }
        let signature = checkChange(windows: windows, now: now)
        // Nothing drawn since the last frame: the player holds it.
        if signature == lastFrameSignature, touchesDown == 0, now - lastFrameAt < Self.keepAlive { return }
        frameInFlight = true
        let generation = settings.generation
        renderMasked(windows: windows, masking: settings.masking, shortSide: frames.shortSide, longMax: 1280) { [weak self] rendered, ts in
            guard let self else { return }
            self.frameInFlight = false
            guard let rendered else { return }
            self.lastFrameAt = now
            self.lastFrameSignature = signature
            self.stats.frames += 1
            self.stats.totalCost += rendered.cost
            self.stats.maxCost = max(self.stats.maxCost, rendered.cost)
            if rendered.cost > Self.frameBudget { self.skipNext = true }
            let quality = frames.quality
            let output = self.output
            Self.encodeQueue.async {
                guard let jpeg = FrameRenderer.jpeg(rendered.image, quality: quality, maxBytes: FramesContainer.frameMaxBytes) else { return }
                output(.frame(EncodedFrame(ts: ts, width: rendered.width, height: rendered.height, jpeg: jpeg, wireframe: rendered.wireframe)), generation)
            }
        }
    }

    /// Draws a masked frame now; with a wrapper's content on screen
    /// (Flutter), waits for its mask reports to cover the moment, as the
    /// feedback screenshot does, and paints the whole frame when they cannot
    /// (never an unmasked one). `completion` on the main thread, with the
    /// frame's capture time.
    private func renderMasked(
        windows: [UIWindow],
        masking: MaskingConfig,
        shortSide: Int,
        longMax: Int,
        completion: @escaping (FrameRenderer.Rendered?, Int64) -> Void
    ) {
        let hub = ExternalMaskHub.shared
        guard hub.isAttached, hub.contentOnScreen() else {
            let ts = CaptureClock.now()
            return FrameRenderer.capture(windows: windows, masking: masking, shortSide: shortSide, longMax: longMax, keyboard: keyboard) { completion($0, ts) }
        }
        hub.arm()
        let armedAt = CACurrentMediaTime()
        let finish: (FrameRenderer.Rendered?, Int64) -> Void = { rendered, ts in
            hub.disarm()
            completion(rendered, ts)
        }
        func awaitCoverage(_ rendered: FrameRenderer.Rendered, takenAt: CFTimeInterval, renderedAt: CFTimeInterval) {
            guard hub.covers(takenAt, through: renderedAt) || CACurrentMediaTime() - renderedAt > ScreenshotCapture.coverTimeout else {
                DispatchQueue.main.asyncAfter(deadline: .now() + ScreenshotCapture.poll) { awaitCoverage(rendered, takenAt: takenAt, renderedAt: renderedAt) }
                return
            }
            let ts = CaptureClock.ms(at: takenAt)
            switch hub.decide(frameTime: takenAt, through: renderedAt) {
            case .wholeFrame:
                finish(Self.paint([CGRect(origin: .zero, size: rendered.points)], over: rendered), ts)
            case let .rects(rects):
                guard let window = windows.first(where: { !($0 is PresentationWindow) }) ?? windows.first else { return finish(nil, ts) }
                let fixed = window.screen.fixedCoordinateSpace
                let canvas = rects.map { window.convert($0, from: fixed).offsetBy(dx: window.frame.minX, dy: window.frame.minY) }
                finish(Self.paint(canvas, over: rendered), ts)
            }
        }
        func awaitHistory() {
            guard running else { return finish(nil, 0) }
            let t = CACurrentMediaTime()
            if hub.reachesBack(t) {
                let current = FrameRenderer.captureWindows()
                var renderedAt = CFTimeInterval.infinity
                FrameRenderer.capture(windows: current, masking: masking, shortSide: shortSide, longMax: longMax, keyboard: keyboard) { rendered in
                    guard let rendered else { return finish(nil, 0) }
                    awaitCoverage(rendered, takenAt: t, renderedAt: min(renderedAt, CACurrentMediaTime()))
                }
                renderedAt = CACurrentMediaTime()
                return
            }
            guard t - armedAt <= ScreenshotCapture.readyTimeout else { return finish(nil, 0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + ScreenshotCapture.poll) { awaitHistory() }
        }
        awaitHistory()
    }

    /// Paints canvas-point rects over a rendered frame.
    static func paint(_ rects: [CGRect], over rendered: FrameRenderer.Rendered) -> FrameRenderer.Rendered? {
        guard !rects.isEmpty else { return rendered }
        let pixels = CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height)
        let sx = CGFloat(rendered.width) / rendered.points.width
        let sy = CGFloat(rendered.height) / rendered.points.height
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: pixels, format: format).image { context in
            let cg = context.cgContext
            // CGContext's origin is bottom left: flip to draw the image upright.
            cg.saveGState()
            cg.translateBy(x: 0, y: pixels.height)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(rendered.image, in: pixels)
            cg.restoreGState()
            FrameRenderer.maskColor.setFill()
            for rect in rects {
                cg.fill(CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy).insetBy(dx: -1, dy: -1).integral)
            }
        }
        guard let cgImage = image.cgImage else { return nil }
        return FrameRenderer.Rendered(
            image: cgImage,
            width: rendered.width,
            height: rendered.height,
            wireframe: rendered.wireframe,
            points: rendered.points,
            signature: rendered.signature,
            cost: rendered.cost
        )
    }

    // MARK: - Backdrops

    private func checkBackdrop(windows: [UIWindow], now: CFTimeInterval) {
        guard let wish = settings.backdrop, let key = currentKey, !backdropsTaken.contains(key), touchesDown == 0, !frameInFlight,
              now - max(screenSince, lastTouchAt) >= Self.backdropIdle,
              let size = viewport, HeatmapDevice.of(width: size.width) == wish.device,
              wish.rule.matches(ScreenKey.target(key))
        else { return }
        backdropsTaken.insert(key)
        let scale = windows.first?.screen.scale ?? 2
        let shortSide = Int(min(min(size.width, size.height) * scale, 1280))
        frameInFlight = true
        let generation = settings.generation
        renderMasked(windows: windows, masking: wish.masking, shortSide: shortSide, longMax: 1280) { [weak self] rendered, _ in
            guard let self else { return }
            self.frameInFlight = false
            // A screen that changed while it was drawn is tried another time.
            guard let rendered, self.currentKey == key else {
                self.backdropsTaken.remove(key)
                return
            }
            let output = self.output
            Self.encodeQueue.async {
                guard let jpeg = FrameRenderer.jpeg(rendered.image, quality: 0.7, maxBytes: 524_288) else { return }
                output(.backdrop(jpeg: jpeg, screenKey: key), generation)
            }
        }
    }

    /// Lets the caller take a backdrop of a screen again (a failed upload).
    func forgetBackdrop(_ key: String) {
        backdropsTaken.remove(key)
    }
}

enum HeatmapDevice {
    /// `mobile` under 768 points wide.
    static func of(width: CGFloat) -> String { width < 768 ? "mobile" : "desktop" }
}
