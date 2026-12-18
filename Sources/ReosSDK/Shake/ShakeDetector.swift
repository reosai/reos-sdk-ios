import CoreMotion
import Foundation

/// Shake to report without swizzling: the
/// accelerometer at 20 Hz, only while started. A shake is three jolts over
/// 2.3 g within a second; after one, nothing fires for two seconds. Main
/// thread.
final class ShakeDetector {
    static let threshold = 2.3
    static let joltsNeeded = 3
    static let window: TimeInterval = 1
    static let cooldown: TimeInterval = 2

    private let manager = CMMotionManager()
    private let onShake: () -> Void
    private var jolts: [TimeInterval] = []
    private var lastShake: TimeInterval = -.infinity
    private(set) var isRunning = false

    init(onShake: @escaping () -> Void) {
        self.onShake = onShake
    }

    func start() {
        guard !isRunning, manager.isAccelerometerAvailable else { return }
        isRunning = true
        manager.accelerometerUpdateInterval = 1.0 / 20
        manager.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            let a = data.acceleration
            self.sample(magnitude: (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot(), at: data.timestamp)
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopAccelerometerUpdates()
        jolts.removeAll()
    }

    /// One accelerometer sample; true when it completes a shake.
    @discardableResult
    func sample(magnitude: Double, at time: TimeInterval) -> Bool {
        guard magnitude >= Self.threshold, time - lastShake >= Self.cooldown else { return false }
        jolts.append(time)
        jolts.removeAll { time - $0 > Self.window }
        guard jolts.count >= Self.joltsNeeded else { return false }
        jolts.removeAll()
        lastShake = time
        onShake()
        return true
    }
}
