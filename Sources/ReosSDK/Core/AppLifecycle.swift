import UIKit

/// The app's foreground state. Main thread.
protocol AppLifecycle: AnyObject {
    var isActive: Bool { get }
    func start(onActive: @escaping () -> Void, onBackground: @escaping () -> Void)
    /// Asks for background time; call the returned closure when done.
    func beginBackgroundTask(name: String) -> () -> Void
}

final class SystemLifecycle: AppLifecycle {
    private var observers: [NSObjectProtocol] = []

    var isActive: Bool { UIApplication.shared.applicationState == .active }

    func start(onActive: @escaping () -> Void, onBackground: @escaping () -> Void) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            onActive()
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            onBackground()
        })
    }

    func beginBackgroundTask(name: String) -> () -> Void {
        var id = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: name) { end() }
        return { DispatchQueue.main.async { end() } }
    }
}
