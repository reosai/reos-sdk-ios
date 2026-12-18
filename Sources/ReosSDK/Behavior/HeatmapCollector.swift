import Foundation

/// Heatmap views of an app's screens: one view per screen visit of a screen a live heatmap covers,
/// sampled per visit with the heatmap's `sample`, holding the visit's taps.
/// A view is sent on the next screen change and when the app goes to the
/// background, at most 5 per request; a set whose request failed is kept
/// (at most 4) and sent again unchanged, with its `batchId`. Confined to
/// `BehaviorCapture.queue`.
final class HeatmapCollector {
    struct Environment {
        let api: BehaviorAPI
        let sessionToken: () -> String?
        let refreshToken: (@escaping (String?) -> Void) -> Void
        let disabled: () -> Void
        let random: () -> Double
        let uuid: () -> String
    }

    static let maxClicks = 200
    static let viewsPerRequest = 5
    static let keptSets = 4
    static let dwellMaxMs: Int64 = 30 * 60_000
    static let segmentValueUnits = 64

    /// A tap recorded in open visits, for the signal flags that follow it.
    final class TapRef {
        fileprivate var entries: [(visit: Visit, index: Int)] = []
    }

    fileprivate final class Visit {
        let heatmapId: String
        let pageKey: String
        let viewport: HeatmapView.Viewport
        let startTs: Int64
        var clicks: [HeatmapView.Click] = []
        var dropped = 0

        init(heatmapId: String, pageKey: String, viewport: HeatmapView.Viewport, startTs: Int64) {
            self.heatmapId = heatmapId
            self.pageKey = pageKey
            self.viewport = viewport
            self.startTs = startTs
        }
    }

    private(set) var config: HeatmapConfig
    private let env: Environment
    private var visits: [Visit] = []
    private var ready: [HeatmapView] = []
    private var outbox: [HeatmapBatch] = []
    private var sending = false
    private(set) var stopped = false
    /// Moves on every discard: a request answered (or a token refreshed)
    /// for an earlier generation sends nothing more.
    private var generation = 0

    init(config: HeatmapConfig, env: Environment) {
        self.config = config
        self.env = env
    }

    func replaceConfig(_ new: HeatmapConfig) {
        config = new
    }

    var hasOpenVisits: Bool { !visits.isEmpty }
    var isIdle: Bool { !sending && ready.isEmpty }

    // MARK: - Visits

    /// A new screen: the visits of the last one close, and each heatmap
    /// covering this one rolls its sample.
    func screen(key: String, ts: Int64, viewport: (w: Double, h: Double)?, traits: Props) {
        close(at: ts, traits: traits)
        guard !stopped, let viewport else { return }
        let target = ScreenKey.target(key)
        for heatmap in config.heatmaps where heatmap.url.matches(target) && env.random() < heatmap.sample {
            visits.append(Visit(heatmapId: heatmap.id, pageKey: key, viewport: .init(w: max(1, Int(viewport.w.rounded())), h: max(1, Int(viewport.h.rounded()))), startTs: ts))
        }
    }

    func tap(ts: Int64, x: Double, y: Double, target: NativeTarget?) -> TapRef? {
        guard !visits.isEmpty else { return nil }
        let ref = TapRef()
        for visit in visits {
            guard visit.clicks.count < Self.maxClicks else {
                visit.dropped += 1
                continue
            }
            let (ox, oy): (Double, Double)
            if let frame = target?.frame, frame.w > 0, frame.h > 0 {
                ox = Self.fraction((x - frame.x) / frame.w)
                oy = Self.fraction((y - frame.y) / frame.h)
            } else {
                ox = Self.fraction(x / Double(max(visit.viewport.w, 1)))
                oy = Self.fraction(y / Double(max(visit.viewport.h, 1)))
            }
            let sel = target?.frame != nil ? (target?.path ?? "*") : "*"
            visit.clicks.append(HeatmapView.Click(sel: sel, ox: ox, oy: oy, x: max(0, x), y: max(0, y), t: max(0, ts - visit.startTs)))
            ref.entries.append((visit, visit.clicks.count - 1))
        }
        return ref
    }

    func flag(_ ref: TapRef, _ signal: BehaviorSignal) {
        for (visit, index) in ref.entries where index < visit.clicks.count {
            switch signal {
            case .rageClick: visit.clicks[index].rage = true
            case .deadClick: visit.clicks[index].dead = true
            case .errorClick: visit.clicks[index].error = true
            }
        }
    }

    /// Closes the open visits (screen change, background) and sends them.
    func close(at ts: Int64, traits: Props) {
        guard !visits.isEmpty else { return }
        let segment = Self.segment(traits, allowed: config.segmentTraits)
        for visit in visits {
            ready.append(HeatmapView(
                heatmapId: visit.heatmapId,
                pageKey: visit.pageKey,
                device: HeatmapDevice.of(width: CGFloat(visit.viewport.w)),
                viewport: visit.viewport,
                docHeight: Double(visit.viewport.h),
                maxScrollPct: 100,
                dwellMs: min(max(0, ts - visit.startTs), Self.dwellMaxMs),
                startedAt: WireDate.format(Date(timeIntervalSince1970: Double(visit.startTs) / 1000)),
                clicks: visit.clicks,
                droppedClicks: visit.dropped,
                segment: segment,
                newVisitor: config.newVisitor
            ))
        }
        visits.removeAll()
        send()
    }

    /// Drops what is not sent (consent withdrawn, reset).
    func discard() {
        visits.removeAll()
        ready.removeAll()
        outbox.removeAll()
        generation += 1
        sending = false
    }

    func stop() {
        discard()
        stopped = true
    }

    // MARK: - Sending

    func send() {
        guard !stopped, !sending else { return }
        while !ready.isEmpty {
            let views = Array(ready.prefix(Self.viewsPerRequest))
            ready.removeFirst(views.count)
            outbox.append(HeatmapBatch(batchId: env.uuid(), views: views))
        }
        if outbox.count > Self.keptSets { outbox.removeFirst(outbox.count - Self.keptSets) }
        guard let batch = outbox.first, let token = env.sessionToken() else { return }
        sending = true
        post(batch, token: token, retried: false)
    }

    private func post(_ batch: HeatmapBatch, token: String, retried: Bool) {
        let generation = generation
        env.api.postJSON("behavior/heatmap", bearer: token, body: batch) { [weak self] answer in
            // Discarded since (consent withdrawn, reset): nothing more for it.
            guard let self, self.generation == generation else { return }
            self.sending = false
            switch answer {
            case let .ok(object):
                self.outbox.removeAll { $0.batchId == batch.batchId }
                if object["capped"] == .bool(true) {
                    // At the org's cap: nothing more until the next init.
                    self.stop()
                    return
                }
                self.send()
            case .disabled:
                self.stop()
                self.env.disabled()
            case .tokenRefused where !retried:
                self.sending = true
                self.env.refreshToken { [weak self] fresh in
                    guard let self, self.generation == generation else { return }
                    self.sending = false
                    guard let fresh, !self.stopped, self.outbox.contains(where: { $0.batchId == batch.batchId }) else { return }
                    self.sending = true
                    self.post(batch, token: fresh, retried: true)
                }
            case .refused:
                // Malformed for this server: never sent again.
                self.outbox.removeAll { $0.batchId == batch.batchId }
                self.send()
            case .failed, .rateLimited, .tokenRefused:
                break // kept for the next send
            }
        }
    }

    // MARK: - Helpers

    static func fraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (min(max(value, 0), 1) * 1000).rounded() / 1000
    }

    /// The allowlisted traits a view carries: short strings that are not an
    /// e-mail address or a phone number, numbers and booleans.
    static func segment(_ traits: Props, allowed: [String]) -> [String: ReosValue] {
        var out: [String: ReosValue] = [:]
        for key in allowed {
            guard let value = traits[key] else { continue }
            switch value {
            case let .string(s):
                guard s.utf16.count <= segmentValueUnits, !looksPersonal(s) else { continue }
                out[key] = .string(s)
            case .int, .bool:
                out[key] = value
            case let .double(d) where d.isFinite:
                out[key] = value
            default:
                continue
            }
        }
        return out
    }

    static func looksPersonal(_ value: String) -> Bool {
        if value.contains("@"), value.contains(".") { return true }
        let digits = value.unicodeScalars.filter { $0.properties.numericType == .decimal }.count
        let phoneish = value.unicodeScalars.allSatisfy { $0.properties.numericType == .decimal || " +-().".unicodeScalars.contains($0) }
        return phoneish && digits >= 7
    }
}
