import Foundation

/// The identity queue: `init` and `identify` run one at
/// a time in call order, each finishing (response applied, or failed after its
/// timeout) before the next starts. Confined to the core's queue: every
/// method, and every operation's `done`, runs there.
final class SerialOperationQueue {
    typealias Operation = (_ done: @escaping () -> Void) -> Void

    private var pending: [Operation] = []
    private var running = false
    private var runId = 0
    private var inFlight: [RequestHandle] = []

    var isIdle: Bool { !running && pending.isEmpty }

    func enqueue(_ operation: @escaping Operation) {
        pending.append(operation)
        if !running { runNext() }
    }

    /// Records a request of the running operation, so `cancelAll` can stop it.
    func track(_ handle: RequestHandle) {
        if running { inFlight.append(handle) }
    }

    /// Drops every queued operation and cancels the running one's requests.
    /// The running operation still calls `done` (its response is ignored by
    /// generation), which then starts whatever was enqueued after this call.
    func cancelAll() {
        pending.removeAll()
        let handles = inFlight
        inFlight.removeAll()
        handles.forEach { $0.cancel() }
    }

    private func runNext() {
        guard !pending.isEmpty else {
            running = false
            return
        }
        running = true
        runId += 1
        let id = runId
        let operation = pending.removeFirst()
        operation { [weak self] in
            guard let self, self.running, self.runId == id else { return }
            self.inFlight.removeAll()
            self.runNext()
        }
    }
}
