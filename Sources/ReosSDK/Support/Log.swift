import Foundation
import os

/// The SDK's only logger. Messages never carry tokens, keys, `userHash`,
/// traits or property values, so they are logged as
/// public strings.
enum Log {
    private static let logger = Logger(subsystem: "ai.reos.sdk", category: "sdk")
    private static let state = Locked(LogState())

    private struct LogState {
        var level: ReosLogLevel = .warning
        var onceKeys: Set<String> = []
    }

    static var level: ReosLogLevel {
        get { state.read { $0.level } }
        set { state.write { $0.level = newValue } }
    }

    static func debug(_ message: @autoclosure () -> String) { emit(.debug, message) }
    static func info(_ message: @autoclosure () -> String) { emit(.info, message) }
    static func warning(_ message: @autoclosure () -> String) { emit(.warning, message) }
    static func error(_ message: @autoclosure () -> String) { emit(.error, message) }

    /// Logs a message once per process for `key`.
    static func once(_ key: String, _ level: ReosLogLevel, _ message: @autoclosure () -> String) {
        let first = state.write { $0.onceKeys.insert(key).inserted }
        if first { emit(level, message) }
    }

    private static func emit(_ level: ReosLogLevel, _ message: () -> String) {
        guard level != .none, level >= self.level else { return }
        let text = message()
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .warning: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        case .none: break
        }
    }
}

/// A value behind a lock, for the little state read from several threads.
final class Locked<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func read<T>(_ body: (Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(value)
    }

    @discardableResult
    func write<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
