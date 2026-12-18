import Foundation

/// Frustration signals on the device, a port of the server's
/// `createSignalDetector`. The server's run over the clip is the
/// truth; the SDK runs the same rules only to fire `signal` triggers and to
/// flag heatmap taps. Feed it in time order.
final class SignalDetector<Ref> {
    static var rageThreshold: Int { 3 }
    static var rageWindowMs: Int64 { 1000 }
    static var rageRadius: Double { 40 }
    static var deadWindowMs: Int64 { 1000 }
    static var deadLeadMs: Int64 { 100 }
    static var errorWindowMs: Int64 { 1000 }

    struct Click {
        let t: Int64
        let x: Double
        let y: Double
        let interactive: Bool
        let ref: Ref
        fileprivate let serial: Int
    }

    struct Hit {
        let signal: BehaviorSignal
        let t: Int64
        let click: Ref
        let clicks: [Ref]
    }

    private let onSignal: (Hit) -> Void
    private var burst: (x: Double, y: Double, lastAt: Int64, clicks: [Click])?
    private var pending: [Click] = []
    private var recent: [Click] = []
    private var erred: Set<Int> = []
    private var lastActivity = Int64.min
    private var serial = 0

    init(onSignal: @escaping (Hit) -> Void) {
        self.onSignal = onSignal
    }

    func click(t: Int64, x: Double, y: Double, interactive: Bool, ref: Ref) {
        settle(t)
        serial += 1
        let c = Click(t: t, x: x, y: y, interactive: interactive, ref: ref, serial: serial)
        if var b = burst, c.t - b.lastAt < Self.rageWindowMs, hypot(c.x - b.x, c.y - b.y) <= Self.rageRadius {
            b.lastAt = c.t
            b.clicks.append(c)
            burst = b
        } else {
            burst = (c.x, c.y, c.t, [c])
        }
        if let b = burst, b.clicks.count >= Self.rageThreshold {
            onSignal(Hit(signal: .rageClick, t: c.t, click: c.ref, clicks: b.clicks.map(\.ref)))
        }
        if c.interactive, lastActivity == Int64.min || lastActivity < c.t - Self.deadLeadMs { pending.append(c) }
        recent.append(c)
    }

    /// A change, screen, scroll, input or keyboard at `t`.
    func activity(_ t: Int64) {
        if t > lastActivity { lastActivity = t }
        settle(t)
        pending.removeAll { t >= $0.t - Self.deadLeadMs && t <= $0.t + Self.deadWindowMs }
    }

    func error(_ t: Int64) {
        settle(t)
        for c in recent where t >= c.t && t - c.t <= Self.errorWindowMs && !erred.contains(c.serial) {
            erred.insert(c.serial)
            onSignal(Hit(signal: .errorClick, t: t, click: c.ref, clicks: [c.ref]))
        }
    }

    func tick(_ now: Int64) { settle(now) }

    /// The stream ends at `now`: windows that ended by then settle, the rest
    /// are forgotten.
    func end(_ now: Int64) {
        settle(now)
        pending.removeAll()
    }

    private func settle(_ now: Int64) {
        var open: [Click] = []
        for c in pending {
            if c.t + Self.deadWindowMs <= now {
                onSignal(Hit(signal: .deadClick, t: c.t + Self.deadWindowMs, click: c.ref, clicks: [c.ref]))
            } else {
                open.append(c)
            }
        }
        pending = open
        recent.removeAll { $0.t + Self.errorWindowMs < now }
        let live = Set(recent.map(\.serial))
        erred = erred.intersection(live)
    }
}
